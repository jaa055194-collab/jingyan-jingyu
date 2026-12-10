import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 11, 26);
const _down = HostRequestException(Failure(FailureCode.unavailable, 'down'));
const _hello = <String, Object?>{
  'v': '1.0',
  'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

Street3DStreet _street({
  bool empty = false,
  bool offline = false,
  DateTime? cachedAt,
  bool pendingVillaSync = false,
  String? syncNotice,
  int version = 1,
  bool furnished = false,
  bool includeFriend = false,
}) => Street3DStreet(
  spaces: [
    if (!empty)
      Street3DSpace(
        layout: WorldSpaceLayout(
          spaceId: 'alice',
          version: version,
          style: 'seaside',
          mainColor: '#4f8fbf',
          rooms: furnished
              ? [
                  const WorldRoomLayout(
                    roomId: 'living',
                    name: '客厅',
                    furniture: [
                      WorldFurniturePlacement(
                        itemId: 'sofa',
                        assetId: 'preset:sofa',
                        x: 0,
                        y: 0,
                        z: 0,
                        rotation: 0,
                      ),
                    ],
                  ),
                ]
              : const [],
          updatedAt: _now,
        ),
        slot: 0,
        label: '我的别墅',
        relation: Street3DRelation.self,
      ),
    if (includeFriend)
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
  people: {
    'alice': const Street3DPerson('我', Street3DRole.self),
    if (includeFriend) 'bob': const Street3DPerson('阿青', Street3DRole.friend),
  },
  offline: offline,
  cachedAt: cachedAt,
  pendingVillaSync: pendingVillaSync,
  syncNotice: syncNotice,
);

WorldPresenceRecord _record(String id) => WorldPresenceRecord(
  residentId: id,
  spaceId: 'alice',
  x: 1,
  y: 0,
  z: -3,
  motion: 'walk',
  updatedAt: _now,
);

class _Source implements Street3DDataSource {
  _Source(this.street, {this.records = const []});

  Street3DStreet street;
  List<WorldPresenceRecord> records;
  Object? loadError;
  Object? presenceError;
  Completer<List<WorldPresenceRecord>>? presenceGate;
  var loads = 0;
  var presenceCalls = 0;

  @override
  Future<Street3DStreet> loadStreet() async {
    loads += 1;
    final error = loadError;
    if (error != null) throw error;
    return street;
  }

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async {
    presenceCalls += 1;
    final gate = presenceGate;
    if (gate != null) await gate.future;
    final error = presenceError;
    if (error != null) throw error;
    return records;
  }
}

class _VisitSource extends _Source implements Street3DVisitSource {
  _VisitSource(super.street);

  String? hostOwnerId;
  Map<String, Object?>? graph;
  WorldJourney journey = WorldJourney(
    journeyId: 'j1',
    residentId: 'alice',
    hostOwnerId: 'bob',
    location: 'yard',
    status: 'en_route',
    updatedAt: _now,
  );

  @override
  bool get visitAvailable => true;

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
  }) async {
    this.hostOwnerId = hostOwnerId;
    this.graph = graph;
    return journey;
  }

  @override
  Future<WorldJourney?> currentVisit() async => journey;
}

/// Online walk source: records intents and answers with a host position.
class _WalkSource extends _Source implements Street3DWalkSource {
  _WalkSource(super.street);

  var calls = 0;
  final intents = <(double, double, int)>[];
  Completer<WorldWalkSnapshot>? gate;
  Object? walkError;

  @override
  bool get walkAvailable => true;

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) async {
    calls += 1;
    intents.add((dx, dz, seq));
    final gate = this.gate;
    if (gate != null) await gate.future;
    final error = walkError;
    if (error != null) throw error;
    return WorldWalkSnapshot(
      seq: seq,
      record: WorldPresenceRecord(
        residentId: 'alice',
        spaceId: 'street',
        x: 0.5,
        y: 0,
        z: -1,
        motion: 'walk',
        updatedAt: _now,
        yaw: 1.57,
      ),
    );
  }
}

/// v1.6 online door source: returns a real layout and host door states.
class _DoorSource extends _WalkSource implements Street3DDoorSource {
  _DoorSource(super.street)
    : homeLayout = WorldSpaceLayout(
        spaceId: 'alice',
        version: 1,
        style: 'modern',
        mainColor: null,
        rooms: [
          const WorldRoomLayout(
            roomId: 'living',
            name: '客厅',
            furniture: [
              WorldFurniturePlacement(
                itemId: 'sofa',
                assetId: 'preset:sofa',
                x: 0,
                y: 0,
                z: 0,
                rotation: 0,
              ),
            ],
          ),
          const WorldRoomLayout(roomId: 'bedroom', name: '卧室', furniture: []),
        ],
        updatedAt: _now,
      );

  final WorldSpaceLayout homeLayout;
  final enters = <(String, String)>[];
  final doors = <(String, String, bool?)>[];
  final rooms = <(String, String, int)>[];

  @override
  bool get doorAvailable => true;

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    enters.add((spaceId, doorId ?? 'front'));
    return WorldHomeEntry(
      layout: homeLayout,
      positions: const [],
      doors: const [],
    );
  }

  @override
  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  }) async {
    doors.add((spaceId, doorId, open));
    return WorldDoorState(
      doorId: doorId,
      state: open ?? true ? 'open' : 'closed',
      revision: 1,
    );
  }

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) async {
    rooms.add((spaceId, roomId, seq));
    return WorldWalkSnapshot(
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
}

/// Stands in for the WebView: records what the screen sends and lets a test
/// speak for the page.
class _EmptyHomePersistence implements ClientPersistence {
  var reads = 0;
  var writes = 0;

  @override
  Future<Map<String, Object?>?> read() async {
    reads += 1;
    return null;
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    writes += 1;
  }
}

class _Surface implements Street3DSurface {
  // Synchronous, so a test's page message is handled before its next pump.
  final _page = StreamController<String>.broadcast(sync: true);
  final failuresIn = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];
  var pauses = 0;
  var resumes = 0;
  var disposed = false;

  @override
  Stream<String> get messages => _page.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => failuresIn.stream;

  @override
  Future<void> send(String json) async {
    sent.add(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<void> pause() async {
    pauses += 1;
  }

  @override
  Future<void> resume() async {
    resumes += 1;
  }

  @override
  void dispose() {
    disposed = true;
  }

  List<String> get types => [for (final m in sent) m['type'] as String];

  List<Map<String, Object?>> payloads(String type) => [
    for (final m in sent)
      if (m['type'] == type) m['payload'] as Map<String, Object?>,
  ];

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
    // Like a platform view, the surface exists only after the first frame.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.onCreated(surface),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _Harness {
  _Harness(this.source, {this.android = true, this.homeRepository});

  final _Source? source;
  final bool android;
  final OfflineHomeRepository? homeRepository;
  final surfaces = <_Surface>[];

  Widget app() => MaterialApp(
    home: Street3DScreen(
      source: source,
      homeRepository: homeRepository,
      surfaceBuilder: android
          ? (context, onCreated) => _View(onCreated, () {
              final surface = _Surface();
              surfaces.add(surface);
              return surface;
            })
          : null,
    ),
  );

  Future<_Surface> open(WidgetTester tester) async {
    await tester.pumpWidget(app());
    await tester.pump();
    return surfaces.last;
  }

  Future<_Surface> connect(WidgetTester tester) async {
    final page = await open(tester);
    page.say('hello', _hello);
    await tester.pump();
    return page;
  }
}

void main() {
  testWidgets(
    'a page that says hello gets hello-ack, the layout and positions',
    (tester) async {
      final source = _Source(
        _street(),
        records: [_record('alice'), _record('bob')],
      );
      final h = _Harness(source);
      final page = await h.open(tester);
      expect(page.sent, isEmpty);
      expect(find.byKey(const Key('street3d-loading')), findsOneWidget);

      page.say('hello', _hello);
      await tester.pump();
      expect(page.types, ['hello-ack', 'layout', 'presence']);
      final spaces = page.payloads('layout').single['spaces'] as List;
      expect((spaces.single as Map)['label'], '我的别墅');
      final residents = page.payloads('presence').single['residents'] as List;
      expect((residents[0] as Map)['role'], 'self');
      expect((residents[1] as Map)['role'] ?? 'other', 'other');

      page.say('ready', {'restored': false, 'spaces': 1, 'residents': 2});
      await tester.pump();
      expect(find.byKey(const Key('street3d-loading')), findsNothing);

      await tester.pump(const Duration(milliseconds: 500));
      final times = [for (final p in page.payloads('presence')) p['t'] as num];
      expect(times, hasLength(2));
      expect(times[1], greaterThan(times[0]));

      await tester.pumpWidget(const SizedBox());
      expect(page.disposed, isTrue);
    },
  );

  testWidgets('positions are read only while the app is in the foreground', (
    tester,
  ) async {
    final source = _Source(_street(), records: [_record('alice')]);
    final page = await _Harness(source).connect(tester);
    expect(source.presenceCalls, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 2));
    expect(source.presenceCalls, 1);
    expect(page.types.last, 'pause');
    expect(page.pauses, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(page.resumes, 1);
    expect(page.types, containsAllInOrder(['pause', 'resume', 'presence']));
    expect(source.presenceCalls, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a resident asks the page to follow it', (tester) async {
    final page = await _Harness(_Source(_street())).connect(tester);
    page.say('tap', {'kind': 'resident', 'id': 'bob', 'spaceId': 'alice'});
    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    expect(page.payloads('focus'), [
      {'kind': 'resident', 'id': 'bob'},
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a friend villa offers a yard visit', (tester) async {
    final page = await _Harness(_Source(_street(includeFriend: true)))
        .connect(tester);

    page.say('tap', {'kind': 'villa', 'id': 'bob'});
    await tester.pump();

    expect(find.text('拜访 阿青'), findsOneWidget);
    expect(find.byKey(const Key('street3d-start-visit')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('yard visit exports the street graph and starts on the host', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final source = _VisitSource(_street(includeFriend: true));
    final page = await _Harness(source).connect(tester);
    page.say('tap', {'kind': 'villa', 'id': 'bob'});
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    final start = tester
        .widget<FilledButton>(find.byKey(const Key('street3d-start-visit')))
        .onPressed;
    expect(start, isNotNull);
    start!.call();
    await tester.pump();

    expect(source.hostOwnerId, 'bob');
    expect(source.graph?['nodes'], isA<List<Object?>>());
    expect(source.graph?['edges'], isA<List<Object?>>());
    expect(find.textContaining('正在前往 阿青'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a crashed WebView explains itself and retry opens a new page', (
    tester,
  ) async {
    final source = _Source(_street());
    final h = _Harness(source);
    final page = await h.connect(tester);
    page.failuresIn.add(
      const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
    );
    await tester.pump();
    expect(find.text('3D 画面意外停止'), findsOneWidget);
    expect(page.disposed, isTrue);

    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(h.surfaces, hasLength(2));
    final again = h.surfaces.last..say('hello', _hello);
    await tester.pump();
    expect(again.types.take(2), ['hello-ack', 'layout']);
    expect(source.loads, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('fatal page errors say what happened; only some can be retried', (
    tester,
  ) async {
    final page = await _Harness(_Source(_street())).connect(tester);
    page.say('error', {'code': 'internal', 'message': 'boom', 'fatal': true});
    await tester.pump();
    expect(find.text('3D 街区出错了'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // Without WebGL the page reports the error instead of saying hello.
    final noGl = await _Harness(_Source(_street())).open(tester);
    noGl.say('error', {
      'code': 'webgl_unavailable',
      'message': 'no context',
      'fatal': true,
    });
    await tester.pump();
    expect(find.text('这台设备不能显示 3D 画面'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a page of another major version gets no hello-ack, only the notice',
    (tester) async {
      final page = await _Harness(_Source(_street())).open(tester);
      page.say('hello', {..._hello, 'v': '2.0'});
      await tester.pump();
      expect(page.sent, isEmpty);
      expect(page.disposed, isTrue);
      expect(find.text('3D 页面和应用版本不一致'), findsOneWidget);
      expect(find.byKey(const Key('street3d-retry')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a street that cannot be read can be retried', (tester) async {
    final source = _Source(_street())..loadError = _down;
    await _Harness(source).open(tester);
    expect(find.text('暂时连不上宿主'), findsOneWidget);

    source.loadError = null;
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(source.loads, 2);
    expect(find.byKey(const Key('street3d-problem')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'an empty street explains how villas appear and reads no positions',
    (tester) async {
      final source = _Source(_street(empty: true));
      final page = await _Harness(source).connect(tester);
      expect(page.types, ['hello-ack', 'layout']);
      expect(source.presenceCalls, 0);
      expect(find.textContaining('街区里还没有别墅'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'positions that keep failing show a notice until they come back',
    (tester) async {
      final source = _Source(_street(), records: [_record('alice')])
        ..presenceError = _down;
      await _Harness(source).connect(tester);
      expect(find.byKey(const Key('street3d-banner')), findsNothing);

      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.textContaining('暂时读不到居民的位置'), findsOneWidget);

      source.presenceError = null;
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('street3d-banner')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'an offline street shows the encrypted-cache banner and stops polling',
    (tester) async {
      final source = _Source(
        _street(
          offline: true,
          cachedAt: DateTime.utc(2026, 11, 30, 3, 25),
          pendingVillaSync: true,
        ),
        records: [_record('alice')],
      );
      final page = await _Harness(source).connect(tester);
      expect(find.textContaining('离线：显示本机加密缓存'), findsOneWidget);
      expect(find.textContaining('居民位置已冻结'), findsOneWidget);
      expect(find.textContaining('你的别墅改动待联网同步'), findsOneWidget);
      // The first cached presence frame is still sent, but no 500ms polling.
      expect(source.presenceCalls, 1);
      expect(page.types, contains('presence'));
      await tester.pump(const Duration(seconds: 2));
      expect(source.presenceCalls, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('an offline street shows the sync notice from the world layer', (
    tester,
  ) async {
    final source = _Source(_street(offline: true, syncNotice: '别墅布局同步冲突，稍后重试'));
    await _Harness(source).connect(tester);
    expect(find.textContaining('别墅布局同步冲突'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('layout versions strictly increase when the street is re-sent', (
    tester,
  ) async {
    final source = _Source(_street(version: 1));
    final page = await _Harness(source).open(tester);
    page.say('hello', _hello);
    await tester.pump();
    List<num> versions() => [
      for (final payload in page.payloads('layout'))
        ((payload['spaces'] as List).single as Map)['version'] as num,
    ];
    expect(versions(), [1]);

    // First edit: a local draft on top of host version 1.
    source.street = _street(version: 2);
    page.say('hello', _hello);
    await tester.pump();
    expect(versions(), [1, 2]);

    // Second edit whose draft version is still host+1: the page must still
    // rebuild, so the sent version has to grow again.
    source.street = _street(version: 2);
    page.say('hello', _hello);
    await tester.pump();
    expect(versions(), [1, 2, 3]);
    expect(versions()[2], greaterThan(versions()[1]));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an empty offline cache explains how to get one', (tester) async {
    final source = _Source(_street())
      ..loadError = const HostRequestException(
        Failure(
          FailureCode.unavailable,
          'cache empty',
          details: {'offlineCacheEmpty': true},
        ),
      );
    await _Harness(source).open(tester);
    expect(find.text('本机还没有街区缓存'), findsOneWidget);
    expect(find.text('没有连接宿主'), findsNothing);
    expect(find.textContaining('编辑自己的别墅'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('retry on a cached street reloads it so it can go live', (
    tester,
  ) async {
    final source = _Source(_street(offline: true));
    final h = _Harness(source);
    final page = await h.connect(tester);
    expect(source.loads, 1);
    source.street = _street();
    page.failuresIn.add(
      const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(source.loads, 2);
    expect(h.surfaces, hasLength(2));
    expect(find.textContaining('离线：显示本机加密缓存'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'own villa tap enters a real interior and returns to the same street',
    (tester) async {
      final storage = _EmptyHomePersistence();
      final repository = OfflineHomeRepository(
        storage: storage,
        selfId: 'alice',
        ownAis: const [],
      );
      final source = _Source(_street(offline: true, furnished: true));
      final page = await _Harness(
        source,
        homeRepository: repository,
      ).connect(tester);
      expect(page.payloads('home'), isEmpty);

      page.say('tap', {'kind': 'villa', 'id': 'alice'});
      await tester.pump();
      await tester.pump();
      await tester.pump();

      final home = page.payloads('home').single;
      expect(home['localDefault'], isTrue);
      expect(((home['space'] as Map)['rooms'] as List), isNotEmpty);
      expect(find.text('我的家（离线）'), findsOneWidget);
      expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
      expect(source.presenceCalls, 1, reason: 'offline presence stays frozen');

      expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

      await tester.tap(find.byKey(const Key('street3d-exit-home')));
      await tester.pump();
      expect(
        page.sent.map((m) => m['type']),
        containsAllInOrder(['home-exit', 'layout', 'focus', 'presence']),
      );
      expect(page.payloads('focus').last, {'kind': 'overview'});
      expect(page.sent.last['type'], 'presence');
      expect(find.text('3D 街区'), findsOneWidget);
      expect(find.byKey(const Key('street3d-home-interior')), findsNothing);

      // The same renderer never turns another user's exterior zoom into entry.
      page.say('tap', {'kind': 'villa', 'id': 'bob'});
      await tester.pump();
      expect(page.payloads('home'), hasLength(1));
      expect(find.text('3D 街区'), findsOneWidget);
      expect(storage.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'empty offline street gets a self-only default home, not an error',
    (tester) async {
      final storage = _EmptyHomePersistence();
      final source = _Source(_street())
        ..loadError = const HostRequestException(
          Failure(
            FailureCode.unavailable,
            'cache empty',
            details: {'offlineCacheEmpty': true},
          ),
        );
      final page = await _Harness(
        source,
        homeRepository: OfflineHomeRepository(
          storage: storage,
          selfId: 'alice',
          ownAis: const [],
        ),
      ).connect(tester);

      expect(find.text('本机还没有街区缓存'), findsNothing);
      final spaces = page.payloads('layout').single['spaces'] as List;
      expect(spaces, hasLength(1));
      expect((spaces.single as Map)['spaceId'], 'alice');
      expect((spaces.single as Map)['label'], '本机默认自宅（未保存）');
      expect(find.textContaining('待联网同步'), findsNothing);
      expect(storage.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a presence response crossing home entry is not published', (
    tester,
  ) async {
    final source = _Source(_street())..presenceGate = Completer();
    final page = await _Harness(
      source,
      homeRepository: OfflineHomeRepository(
        storage: _EmptyHomePersistence(),
        selfId: 'alice',
        ownAis: const [],
      ),
    ).connect(tester);
    expect(page.types, isNot(contains('presence')));

    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
    source.presenceGate!.complete(source.records);
    await tester.pump();

    expect(page.types, isNot(contains('presence')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('resuming inside home does not restart street polling', (
    tester,
  ) async {
    final source = _Source(_street(offline: true, furnished: true));
    final page = await _Harness(
      source,
      homeRepository: OfflineHomeRepository(
        storage: _EmptyHomePersistence(),
        selfId: 'alice',
        ownAis: const [],
      ),
    ).connect(tester);
    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
    final callsInHome = source.presenceCalls;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();

    expect(source.presenceCalls, callsInHome);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('without a 3D view or a host the page says so', (tester) async {
    await tester.pumpWidget(_Harness(_Source(_street()), android: false).app());
    expect(find.text('这个平台还不能显示 3D 街区'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    await tester.pumpWidget(_Harness(null).app());
    expect(find.text('没有连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  group('v1.4 walk authority', () {
    Future<void> settle(WidgetTester tester) async {
      // Widget tests run in fake async: pump flushes the microtasks the walk
      // round-trip completes on (a real Future.delayed would never elapse).
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    testWidgets('hello-ack enables walk and input yields a player correction', (
      tester,
    ) async {
      final source = _WalkSource(_street());
      final page = await _Harness(source).connect(tester);
      final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
      expect((ack['payload'] as Map)['config'], containsPair('walk', true));

      page.say('input', {
        'seq': 3,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.intents, [(1.0, 0.0, 3)]);
      final players = page.payloads('player');
      expect(players, hasLength(1));
      expect(players.single, {
        'seq': 3,
        'x': 0.5,
        'z': -1.0,
        'yaw': 1.57,
      });
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('offline street keeps the player local (no walk, no input)', (
      tester,
    ) async {
      final source = _WalkSource(_street(offline: true));
      final page = await _Harness(source).connect(tester);
      final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
      expect(
        ((ack['payload'] as Map)['config'] as Map).containsKey('walk'),
        isFalse,
      );
      page.say('input', {
        'seq': 1,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.calls, 0);
      expect(page.payloads('player'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('in-flight intents merge to the newest one', (tester) async {
      final source = _WalkSource(_street());
      final page = await _Harness(source).connect(tester);
      page.say('input', {
        'seq': 1,
        'move': {'x': 1.0, 'z': 0.0},
      });
      page.say('input', {
        'seq': 2,
        'move': {'x': 0.0, 'z': 1.0},
      });
      await settle(tester);
      expect(source.intents, [(1.0, 0.0, 1), (0.0, 1.0, 2)]);
      expect(page.payloads('player'), hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an old host without the walk route leaves the page local', (
      tester,
    ) async {
      final source = _WalkSource(_street())..walkError = _down;
      final page = await _Harness(source).connect(tester);
      page.say('input', {
        'seq': 5,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.calls, 1);
      expect(page.payloads('player'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('v1.6 door and indoor walk', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    testWidgets('enter-home applies host layout; door-interact sends door-state', (
      tester,
    ) async {
      final source = _DoorSource(_street(furnished: true));
      final page = await _Harness(source).connect(tester);
      page.say('enter-home', {'spaceId': 'alice', 'doorId': 'front'});
      await settle(tester);
      expect(source.enters, [('alice', 'front')]);
      expect(page.types, contains('home'));
      expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);

      page.say('door-interact', {'doorId': 'front', 'open': true});
      await settle(tester);
      expect(source.doors, [('alice', 'front', true)]);
      expect(page.payloads('door-state').single, {
        'doorId': 'front',
        'state': 'open',
      });
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('room-change is forwarded to the host before switching room', (
      tester,
    ) async {
      final source = _DoorSource(_street(furnished: true));
      final page = await _Harness(source).connect(tester);
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      page.say('room-change', {'roomId': 'bedroom'});
      await settle(tester);
      expect(source.rooms, [('alice', 'bedroom', 1)]);
      expect(page.types, contains('home-room'));
      expect(page.payloads('home-room').single['roomId'], 'bedroom');
      await tester.pumpWidget(const SizedBox());
    });
  });
}
