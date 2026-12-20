import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/features/world/offline_home_screen.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_quality.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_telemetry.dart';
import 'package:client_flutter/features/world/world_offline.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;
  var reads = 0;
  var writes = 0;

  @override
  Future<Map<String, Object?>?> read() async {
    reads += 1;
    return snapshot;
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    writes += 1;
    snapshot = value;
  }
}

class _Surface implements Street3DSurface {
  final _messages = StreamController<String>.broadcast(sync: true);
  final _failures = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];
  var disposed = false;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => _failures.stream;

  @override
  Future<void> send(String json) async {
    sent.add(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  void dispose() {
    disposed = true;
  }

  List<Map<String, Object?>> payloads(String type) => [
    for (final message in sent)
      if (message['type'] == type)
        (message['payload'] as Map).cast<String, Object?>(),
  ];

  void hello() {
    _messages.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'payload': {
          'v': '1.0',
          'caps': ['tap', 'camera', 'stats', 'focus', 'theme', 'home'],
          'renderer': {'three': 'r160', 'webgl': 2},
        },
      }),
    );
  }

  void say(String type, Map<String, Object?> payload) => _messages.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1764115200000, 'payload': payload}),
  );
}

class _View extends StatefulWidget {
  const _View(this.onCreated, this.surface);

  final ValueChanged<Street3DSurface> onCreated;
  final _Surface surface;

  @override
  State<_View> createState() => _ViewState();
}

class _ViewState extends State<_View> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.onCreated(widget.surface),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

const _ownAis = [
  ShellOwnedAi(accountId: 'ai1', displayName: '小鲸', disabled: false),
];

OfflineHomeRepository _repository(_MemoryPersistence storage) =>
    OfflineHomeRepository(storage: storage, selfId: 'alice', ownAis: _ownAis);

Future<_MemoryPersistence> _seededStorage() async {
  final storage = _MemoryPersistence();
  await OfflineWorldDataSource(
    storage: storage,
    selfId: 'alice',
    ownAis: _ownAis,
    isOnline: () => false,
  ).saveOwnVilla(style: 'forest');
  return storage;
}

Future<_Surface> _open(
  WidgetTester tester,
  OfflineHomeRepository repository, {
  String? spaceId,
  VoidCallback? onExit,
  Street3DQuality quality = street3dDefaultQuality,
  bool captureStats = false,
  Street3DTelemetryController? telemetry,
}) async {
  final surface = _Surface();
  await tester.pumpWidget(
    MaterialApp(
      home: OfflineHomeScreen(
        repository: repository,
        spaceId: spaceId,
        onExit: onExit,
        quality: quality,
        captureStats: captureStats,
        telemetry: telemetry,
        surfaceBuilder: (context, onCreated) => _View(onCreated, surface),
      ),
    ),
  );
  await tester.pump();
  surface.hello();
  await tester.pump();
  await tester.pump();
  return surface;
}

void main() {
  testWidgets(
    'cached own home enters a real interior with furniture and own AI',
    (tester) async {
      final storage = await _seededStorage();
      final writesAfterSeed = storage.writes;
      var exits = 0;
      final surface = await _open(
        tester,
        _repository(storage),
        onExit: () => exits += 1,
      );

      expect(surface.sent.map((m) => m['type']), ['hello-ack', 'home']);
      final home = surface.payloads('home').single;
      expect(home['localDefault'], isFalse);
      final space = home['space'] as Map;
      expect(space['spaceId'], 'alice');
      expect((space['rooms'] as List).first['furniture'], isNotEmpty);
      expect(
        [
          for (final row in home['residents'] as List)
            (row as Map)['residentId'],
        ],
        ['alice', 'ai1'],
      );
      expect(surface.payloads('focus'), isEmpty);
      expect(find.byKey(const Key('offline-home-interior')), findsOneWidget);
      expect(find.text('我的家（离线）'), findsOneWidget);
      expect(find.textContaining('本机加密缓存'), findsOneWidget);
      expect(find.text('小鲸'), findsOneWidget);
      expect(storage.writes, writesAfterSeed);

      await tester.tap(find.byKey(const Key('offline-home-room-room-2')));
      await tester.pump();
      expect(surface.sent.last['type'], 'home-room');
      expect(surface.sent.last['payload'], {'roomId': 'room-2'});
      expect(
        find.byKey(const Key('offline-home-current-room')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('offline-home-current-room')))
            .data,
        contains('卧室'),
      );

      await tester.tap(find.byKey(const Key('offline-home-exit')));
      expect(exits, 1);
      await tester.pumpWidget(const SizedBox());
      expect(surface.disposed, isTrue);
    },
  );

  testWidgets(
    'empty cache opens a labelled furnished default without a write',
    (tester) async {
      final storage = _MemoryPersistence();
      final surface = await _open(tester, _repository(storage));

      final home = surface.payloads('home').single;
      expect(home['localDefault'], isTrue, reason: jsonEncode(home));
      expect(home['residents'], isNotEmpty);
      final rooms = (home['space'] as Map)['rooms'] as List;
      expect(rooms, isNotEmpty);
      expect(
        rooms.any((room) => (room['furniture'] as List).isNotEmpty),
        isTrue,
      );
      expect(find.text('本机默认自宅（未保存）'), findsWidgets);
      expect(find.textContaining('待联网同步'), findsNothing);
      expect(storage.snapshot, isNull);
      expect(storage.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('another space is denied before storage or WebView access', (
    tester,
  ) async {
    final storage = _MemoryPersistence();
    final surface = _Surface();
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineHomeScreen(
          repository: _repository(storage),
          spaceId: 'bob',
          surfaceBuilder: (context, onCreated) => _View(onCreated, surface),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('离线时只能进入自己的家'), findsOneWidget);
    expect(find.byKey(const Key('offline-home-interior')), findsNothing);
    expect(surface.sent, isEmpty);
    expect(surface.disposed, isFalse);
    expect(storage.reads, 0);
    expect(storage.writes, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'W6: offline entry sends the explicit tier, fixed resolution and capture interval',
    (tester) async {
      final storage = await _seededStorage();
      final telemetry = Street3DTelemetryController();
      final surface = await _open(
        tester,
        _repository(storage),
        quality: Street3DQuality.low,
        captureStats: true,
        telemetry: telemetry,
      );
      final ack = surface.sent.firstWhere((m) => m['type'] == 'hello-ack');
      final config = (ack['payload'] as Map)['config'] as Map;
      expect(config['quality'], 'low');
      expect(config['adaptiveResolution'], false);
      expect(config['statsIntervalMs'], 1000);
      expect(config.containsKey('walk'), isFalse);

      surface.say('stats', {
        'fps': 30,
        'frameMs': 2,
        'calls': 40,
        'mode': 'running',
        'residents': {'shown': 2, 'culled': 0, 'unplaced': 0},
        'window': {
          'frames': 30,
          'durationMs': 1000,
          'windowSeq': 1,
          'segment': 1,
          'intervalsUs': [33300, 33400],
          'fps': 29.98,
        },
      });
      await tester.pump();
      expect(telemetry.windows, hasLength(1));
      expect(telemetry.toWebStatsJson(), {
        'samples': [
          {
            'frames': 30,
            'durationMs': 1000,
            'mode': 'running',
            'shown': 2,
            'culled': 0,
          },
        ],
      });
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('W6: offline entry defaults to high tier with capture off', (
    tester,
  ) async {
    final storage = await _seededStorage();
    final surface = await _open(tester, _repository(storage));
    final ack = surface.sent.firstWhere((m) => m['type'] == 'hello-ack');
    final config = (ack['payload'] as Map)['config'] as Map;
    expect(config['quality'], 'high');
    expect(config['adaptiveResolution'], false);
    expect(config['statsIntervalMs'], 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'R3/W5: offline entry is read-only: interactions disabled, no local faking',
    (tester) async {
      final storage = await _seededStorage();
      final surface = await _open(tester, _repository(storage));
      final ack = surface.sent.firstWhere((m) => m['type'] == 'hello-ack');
      final config = (ack['payload'] as Map)['config'] as Map;
      // The page disables object interaction when the host does not advertise it.
      expect(config['interactions'], false);
      final home = surface.payloads('home').single;
      // Cache-only home never claims object authority or guest scopes.
      expect(home.containsKey('objects'), isFalse);
      expect(home.containsKey('allowedInteractions'), isFalse);
      expect(home.containsKey('viewerId'), isFalse);
      expect(find.byKey(const Key('offline-home-readonly')), findsOneWidget);
      expect(find.textContaining('离线只读：物件互动已停用'), findsOneWidget);

      // A stray page interaction is never forwarded or applied locally.
      final sentBefore = surface.sent.length;
      surface.say('interact', {
        'requestId': 'req-1',
        'action': 'light.toggle',
        'objectId': 'light:living:ceiling',
      });
      await tester.pump();
      expect(surface.sent.length, sentBefore);
      expect(find.byKey(const Key('offline-home-notice')), findsOneWidget);
      expect(
        find.text(street3dReasonText('offline')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('offline-home-interior')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
