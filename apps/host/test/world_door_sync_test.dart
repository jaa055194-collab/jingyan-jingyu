library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _CapturingSink implements WorldFrameSink {
  final List<WorldSnapshotFrame> snapshots = <WorldSnapshotFrame>[];

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isOk && decoded.value is WorldSnapshotFrame) {
      snapshots.add(decoded.value as WorldSnapshotFrame);
    }
  }
}

void main() {
  const owner = Principal(accountId: 'owner_b', deviceId: 'phone');

  group('door routes and world sync share authoritative state', () {
    late FakeClock clock;
    late InMemoryPresenceService presence;
    late WorldSyncService sync;
    late _CapturingSink sink;
    late Router router;

    setUp(() async {
      clock = FakeClock(DateTime.utc(2026, 12, 11));
      presence = InMemoryPresenceService(clock: clock);
      final module = WorldModule(presence: presence, clock: clock);
      final services = HostServices();
      await module.configure(services);
      sync = services.get<WorldSyncService>();
      sink = _CapturingSink();
      sync.attachSink(sink);
      router = Router();
      module.mount(router);
    });

    Future<HostResponse> call(
      String method,
      String path, {
      Object? body,
    }) async {
      final match = router.match(method, path)!;
      return match.handler(
        HostRequest(
          method: method,
          path: path,
          principal: owner,
          body: body,
          pathParams: match.pathParams,
        ),
      );
    }

    Future<void> registerHome() async {
      final registered = await presence.registerResident(
        residentId: 'owner_b',
        homeSpaceId: 'villa_b',
      );
      expect(
        registered.isOk,
        isTrue,
        reason: registered.failureOrNull?.message,
      );
    }

    test(
      'a door opened by the door route appears in the next pushed snapshot',
      () async {
        await registerHome();
        final watched = await call(
          'POST',
          Routes.worldWatch,
          body: {
            'spaceIds': ['villa_b'],
          },
        );
        expect(watched.status, 200);

        final opened = await call(
          'POST',
          Routes.worldSpaceDoor
              .replaceFirst('{spaceId}', 'villa_b')
              .replaceFirst('{doorId}', 'front'),
          body: {'open': true},
        );
        expect(opened.status, 200);
        await sync.tick();

        expect(
          sink.snapshots.last.doors,
          contains(
            equals({'doorId': 'front', 'state': 'open', 'revision': 1}),
          ),
        );
      },
    );

    test(
      'a door opened by a world action is returned by the door list route',
      () async {
        await registerHome();
        final action = await call(
          'POST',
          Routes.worldActions,
          body: {
            'commandId': 'open-front',
            'kind': WorldActionKind.doorOpen,
            'spaceId': 'villa_b',
            'targetId': 'front',
          },
        );
        expect(action.status, 200);

        final listed = await call(
          'GET',
          Routes.worldSpaceDoors.replaceFirst('{spaceId}', 'villa_b'),
        );
        expect(listed.status, 200);
        final doors = (listed.json! as Map<String, Object?>)['doors']! as List;
        expect(doors, hasLength(1));
        expect((doors.single as Map)['doorId'], 'front');
        expect((doors.single as Map)['state'], DoorStatus.open.wire);
      },
    );
  });
}
