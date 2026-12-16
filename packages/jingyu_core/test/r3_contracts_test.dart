import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

void main() {
  final sample = jsonDecode(File('samples/r3.json').readAsStringSync()) as Map;
  final families = (sample['families'] as List).cast<Map<String, Object?>>();
  final calls = <Map<String, Object?>>[
    for (final family in families)
      ...(family['calls'] as List).cast<Map<String, Object?>>(),
  ];

  test(
    'synthetic samples cover all seven interface families and all fifteen methods',
    () {
      expect(families.map((f) => f['unit']), [
        'M1',
        'A1/A2',
        'T1/T2',
        'W2/W3',
        'D2/G4a',
        'G1/G2',
        'G3b/G4b',
      ]);
      expect(calls, hasLength(15));
      expect(calls.map((c) => c['method']).toSet(), {
        'enqueueInTransaction',
        'resolveVisibleRef',
        'openContent',
        'snapshotForRequest',
        'claimDue',
        'commitDelivery',
        'enterHome',
        'subscribeHome',
        'requestDocument',
        'create_document',
        'setEnabled',
        'openOfficialUi',
        'leaveOfficialUi',
        'prepareSession',
        'commitTurn',
      });
    },
  );

  for (final call in calls) {
    test('${call['method']} preserves both payloads and drops extensions', () {
      for (final side in ['input', 'output']) {
        final payload = call[side]! as Map<String, Object?>;
        final frame = {'v': 1, 'method': call['method'], side: payload};
        expect(
          R3Frame.fromJson({
            ...frame,
            'futureEnvelope': true,
            side: {...payload, 'future': true},
          }).toJson(),
          frame,
        );
      }
    });
  }

  test(
    'legacy v1 frame without version still reads and rejects missing required fields',
    () {
      final legacy = R3Frame.fromJson({
        'method': 'commitTurn',
        'error': 'future_code',
      });
      expect(legacy.toJson(), {
        'v': 1,
        'method': 'commitTurn',
        'error': 'future_code',
      });
      expect(
        () => R3Frame.fromJson({
          'method': 'claimDue',
          'input': {'now': 10},
        }),
        throwsFormatException,
      );
      expect(
        () => R3Frame.fromJson({
          'method': 'enqueueInTransaction',
          'input': {'message': 1, 'origin': 'local', 'revision': 1},
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'rejects unsupported version, unknown methods, ambiguous frames and malformed limits',
    () {
      for (final wire in [
        {'v': 2, 'error': 'conflict'},
        {'method': 'futureMethod', 'error': 'conflict'},
        {'method': 'openContent'},
        {'method': 'openContent', 'error': 'revoked', 'output': {}},
        {
          'method': 'openContent',
          'input': {'refId': 'r', 'version': 1, 'offset': 0, 'length': 0},
        },
        {
          'method': 'openContent',
          'input': {'refId': 'r', 'version': 1, 'offset': -1, 'length': 1},
        },
        {
          'method': 'claimDue',
          'input': {'now': 1, 'limit': 0},
        },
        {
          'method': 'claimDue',
          'input': {'now': 1, 'limit': 1},
          'output': {
            'leases': [
              {'taskId': 't', 'generation': 0},
            ],
          },
        },
        {
          'method': 'commitDelivery',
          'input': {'taskId': 't', 'generation': 1, 'result': 'sent'},
          'output': {},
        },
        {
          'method': 'commitDelivery',
          'input': {'taskId': 't', 'generation': 1, 'result': 'sent'},
          'output': {'messageId': 'm', 'terminal': 'cancelled'},
        },
      ]) {
        expect(() => R3Frame.fromJson(wire), throwsFormatException);
      }
    },
  );

  test('typed error codes survive including unknown remote codes', () {
    final conflict = R3Frame.fromJson({
      'v': 1,
      'method': 'openContent',
      'error': 'conflict',
    });
    expect(conflict.error?.code, 'conflict');
    expect(conflict.payload, isNull);
    expect(
      () => R3Frame.fromJson({
        'method': 'openContent',
        'error': 'conflict',
        'output': {},
      }),
      throwsFormatException,
    );
  });

  test('document submission and execution receipts are distinct contracts', () {
    final submission = R3Frame.fromJson({
      'v': 1,
      'method': 'requestDocument',
      'output': {'requestId': 'req-1', 'status': 'pending_approval'},
    });
    expect(submission.payload, isA<DocumentSubmissionReceipt>());
    expect(
      (submission.payload! as DocumentSubmissionReceipt).status,
      'pending_approval',
    );
    final executed = R3Frame.fromJson({
      'v': 1,
      'method': 'create_document',
      'output': {
        'artifactId': 'a1',
        'version': 3,
        'bytes': 3,
        'digest': 'sha256:abc',
        'previewRef': 'r1',
        'delivery': 'delivered',
      },
    });
    expect(executed.payload, isA<DocumentReceipt>());
    expect((executed.payload! as DocumentReceipt).delivery, 'delivered');
  });

  test('all seven interfaces are implementable against the typed payloads', () {
    final followUps = _FollowUps();
    final content = _Content();
    final delivery = _Delivery();
    final home = _Home();
    final documents = _Documents();
    final official = _Official();
    final turns = _Turns();
    expect(followUps, isA<MessageFollowUps<Object>>());
    expect(content, isA<VisibleContent>());
    expect(delivery, isA<ScheduledDelivery>());
    expect(home, isA<HomeAccess>());
    expect(documents, isA<Documents>());
    expect(official, isA<OfficialService>());
    expect(turns, isA<TurnExchange>());
  });
}

final class _FollowUps implements MessageFollowUps<Object> {
  @override
  Future<EnqueueReceipt> enqueueInTransaction(
    Object tx,
    String message,
    String origin,
    int revision,
  ) async => const EnqueueReceipt(indexAck: true, eventAck: false);
}

final class _Content implements VisibleContent {
  @override
  Stream<List<int>> openContent(String refId, int version, ByteRange range) =>
      Stream.value(const [1, 2, 3]);

  @override
  Future<VisibleRefReceipt> resolveVisibleRef(
    String principal,
    String refId,
    String purpose,
  ) async => const VisibleRefReceipt(version: 1, mime: 'text/plain', bytes: 3);
}

final class _Delivery implements ScheduledDelivery {
  @override
  Future<List<Lease>> claimDue(int now, int limit) async => const [
    Lease('t1', 1),
  ];

  @override
  Future<DeliveryReceipt> commitDelivery(Lease lease, String result) async =>
      const DeliveryReceipt(messageId: 'm1');

  @override
  Future<SnapshotReceipt> snapshotForRequest(
    String scope,
    String requestId,
  ) async => const SnapshotReceipt(fixedAtMs: 1, snapshotId: 'snap');
}

final class _Home implements HomeAccess {
  @override
  Future<HomeReceipt> enterHome(String spaceId, String doorId) async =>
      const HomeReceipt(epoch: 1, lastEventSeq: 0, snapshot: {});

  @override
  Stream<SubscriptionReceipt> subscribeHome(
    String spaceId,
    int epoch,
    int lastEventSeq,
  ) => const Stream.empty();
}

final class _Documents implements Documents {
  @override
  Future<DocumentReceipt> createDocument(
    String format,
    String name,
    R3Json ir, [
    int? baseVersion,
  ]) async => const DocumentReceipt(
    artifactId: 'a1',
    version: 1,
    bytes: 0,
    digest: 'sha256:empty',
    previewRef: 'r1',
    delivery: 'pending',
  );

  @override
  Future<DocumentSubmissionReceipt> requestDocument(
    String format,
    String name,
    R3Json ir, [
    int? baseVersion,
  ]) async => const DocumentSubmissionReceipt(
    requestId: 'req-1',
    status: 'pending_approval',
  );
}

final class _Official implements OfficialService {
  @override
  Stream<ServiceReceipt> get states => const Stream.empty();

  @override
  Future<LeaveUiReceipt> leaveOfficialUi() async =>
      const LeaveUiReceipt(open: false);

  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) async =>
      const OpenUiReceipt(open: true);

  @override
  Future<ServiceReceipt> setEnabled(bool desired, String account) async =>
      ServiceReceipt(generation: 1, enabled: desired);
}

final class _Turns implements TurnExchange {
  @override
  Future<TurnReceipt> commitTurn(TurnSource source, R3Json result) async =>
      const TurnReceipt(messages: {}, artifacts: {});

  @override
  Future<SessionReceipt> prepareSession(
    String binding,
    int cutoff,
    int revision,
  ) async =>
      SessionReceipt(sessionId: 'ss1', generation: 1, expectedBoundary: cutoff);
}
