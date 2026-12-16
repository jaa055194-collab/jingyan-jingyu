// R3/W0 screen-level reproduction (production Street3DScreen + fake WebView surface).
// Keeps the real widget code untouched; the surface stands in for the Android WebView.
//   cd apps/client_flutter && flutter test --no-pub evidence/r3/batch0/W0/flutter/w0_screen_repro_test.dart
import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 11, 26);
const _hello = <String, Object?>{
  'v': '1.0',
  'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

Street3DStreet _street() => Street3DStreet(
  spaces: [
    Street3DSpace(
      layout: WorldSpaceLayout(
        spaceId: 'alice',
        version: 1,
        style: 'seaside',
        mainColor: '#4f8fbf',
        rooms: const [],
        updatedAt: _now,
      ),
      slot: 0,
      label: '我的别墅',
      relation: Street3DRelation.self,
    ),
    Street3DSpace(
      layout: WorldSpaceLayout(
        spaceId: 'bob',
        version: 1,
        style: 'forest',
        mainColor: null,
        rooms: const [],
        updatedAt: _now,
      ),
      slot: 1,
      label: '阿青',
      relation: Street3DRelation.friend,
    ),
  ],
  people: const {
    'alice': Street3DPerson('我', Street3DRole.self),
    'bob': Street3DPerson('阿青', Street3DRole.friend),
  },
  offline: false,
);

WorldPresenceRecord _record(String id, String space) => WorldPresenceRecord(
  residentId: id,
  spaceId: space,
  x: 1,
  y: 0,
  z: -3,
  motion: 'walk',
  updatedAt: _now,
);

class _Source
    implements Street3DDataSource, Street3DVisitSource, Street3DDoorSource {
  _Source(this.street);

  final Street3DStreet street;
  var loads = 0;
  var presenceCalls = 0;
  final enters = <(String, String)>[];

  @override
  Future<Street3DStreet> loadStreet() async {
    loads += 1;
    return street;
  }

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async {
    presenceCalls += 1;
    return [_record('alice', 'alice'), _record('bob', 'bob')];
  }

  @override
  bool get visitAvailable => true;

  @override
  bool get doorAvailable => true;

  @override
  bool get walkAvailable => true;

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) async => WorldWalkSnapshot(
    seq: seq,
    record: WorldPresenceRecord(
      residentId: 'alice',
      spaceId: 'alice',
      x: 0.5,
      y: 0,
      z: -1,
      motion: 'walk',
      updatedAt: _now,
    ),
  );

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
  }) async => WorldJourney(
    journeyId: 'j1',
    residentId: 'alice',
    hostOwnerId: hostOwnerId,
    location: 'yard',
    status: 'en_route',
    updatedAt: _now,
  );

  @override
  Future<WorldJourney?> currentVisit() async => null;

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    enters.add((spaceId, doorId ?? 'front'));
    return WorldHomeEntry(
      layout: WorldSpaceLayout(
        spaceId: spaceId,
        version: 1,
        style: 'modern',
        mainColor: null,
        rooms: const [
          WorldRoomLayout(roomId: 'living', name: '客厅', furniture: []),
        ],
        updatedAt: _now,
      ),
      positions: [
        WorldPresenceRecord(
          residentId: spaceId,
          spaceId: spaceId,
          x: 1,
          y: 0,
          z: -3,
          motion: 'walk',
          updatedAt: _now,
        ),
      ],
      doors: const [],
    );
  }

  @override
  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  }) async => WorldDoorState(
    doorId: doorId,
    state: (open ?? true) ? 'open' : 'closed',
    revision: 1,
  );

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) async => WorldWalkSnapshot(
    seq: seq,
    record: WorldPresenceRecord(
      residentId: 'alice',
      spaceId: spaceId,
      x: 0,
      y: 0,
      z: 0,
      motion: 'idle',
      updatedAt: _now,
      location: 'indoor',
      cellId: roomId,
    ),
  );
}

class _Surface implements Street3DSurface {
  final _page = StreamController<String>.broadcast(sync: true);
  final failuresIn = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];

  @override
  Stream<String> get messages => _page.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => failuresIn.stream;

  @override
  Future<void> send(String json) async {
    sent.add(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  void dispose() {}

  List<String> get types => [for (final m in sent) m['type'] as String];

  void say(String type, Map<String, Object?> payload) => _page.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1764115200000, 'payload': payload}),
  );
}

class _View extends StatefulWidget {
  const _View(this.onCreated, this.make);
  final ValueChanged<Street3DSurface> onCreated;
  final _Surface Function() make;
  @override
  State<_View> createState() => _ViewState();
}

class _ViewState extends State<_View> {
  @override
  void initState() {
    super.initState();
    final surface = widget.make();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.onCreated(surface));
  }

  @override
  Widget build(BuildContext context) =>
      const ColoredBox(color: Color(0xFF1B2430));
}

Widget _app(_Source source, List<_Surface> surfaces) => MaterialApp(
  home: Street3DScreen(
    source: source,
    surfaceBuilder: (context, onCreated) => _View(onCreated, () {
      final surface = _Surface();
      surfaces.add(surface);
      return surface;
    }),
  ),
);

void main() {
  testWidgets('W0 evidence: online own home is shown as an offline snapshot', (
    tester,
  ) async {
    final source = _Source(_street());
    final surfaces = <_Surface>[];
    await tester.pumpWidget(_app(source, surfaces));
    await tester.pump();
    final page = surfaces.last;
    page.say('hello', _hello);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(source.presenceCalls, greaterThan(0));

    page.say('enter-home', {'spaceId': 'alice', 'doorId': 'entry'});
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(source.enters, [('alice', 'entry')]);
    expect(page.types, contains('home'));
    expect(find.text('我的家（离线）'), findsOneWidget);
    expect(find.text('离线：自己的家来自本机加密缓存，居民位置已冻结。'), findsOneWidget);
    expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
    final pollsAtEntry = source.presenceCalls;
    await tester.pump(const Duration(seconds: 6));
    expect(
      source.presenceCalls,
      pollsAtEntry,
      reason: 'presence polling stops inside the home',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('W0 evidence: invited friend entry only shows the hint', (
    tester,
  ) async {
    final source = _Source(_street());
    final surfaces = <_Surface>[];
    await tester.pumpWidget(_app(source, surfaces));
    await tester.pump();
    final page = surfaces.last;
    page.say('hello', _hello);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    page.say('enter-home', {'spaceId': 'bob', 'doorId': 'entry'});
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(source.enters, [('bob', 'entry')]);
    expect(page.types, isNot(contains('home')));
    expect(find.text('已进入好友室内授权范围；好友内景渲染将在后续接入。'), findsOneWidget);
    expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
    expect(find.text('3D 街区'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
