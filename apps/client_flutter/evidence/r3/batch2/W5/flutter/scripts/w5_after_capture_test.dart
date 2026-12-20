// R3/W5 Flutter UI evidence capture — After-only driver (current tree).
//
// Covers W5-only UI that has no baseline counterpart: a fixed action rejected
// by the host (seat occupied / illegal landing) rendered as the lightweight
// Flutter hint above the room bar. The Before counterpart is the plain
// own-interior scene from `w5_capture_test.dart --scenario=seat-occupied`
// (baseline has no interaction path, so the same page request is ignored).
//
// Run with:
//   flutter test --no-pub evidence/r3/batch2/W5/flutter/scripts/w5_after_capture_test.dart \
//     --dart-define=CAPTURE_SCENARIO=seat-occupied|place-no-landing \
//     --dart-define=CAPTURE_DIR=evidence/r3/batch2/W5/flutter \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_quality.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _scenario = String.fromEnvironment('CAPTURE_SCENARIO');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

final _now = DateTime.utc(2026, 12, 20, 12);

const _hello = <String, Object?>{
  'v': '1.9',
  'caps': [
    'tap',
    'camera',
    'stats',
    'focus',
    'theme',
    'home',
    'vrm',
    'interior',
    'interact',
  ],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

class _Surface implements Street3DSurface {
  final _page = StreamController<String>.broadcast(sync: true);
  final _failuresIn = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];

  @override
  Stream<String> get messages => _page.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => _failuresIn.stream;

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

  List<Map<String, Object?>> payloads(String type) => [
    for (final m in sent)
      if (m['type'] == type) (m['payload'] as Map).cast<String, Object?>(),
  ];

  void say(String type, Map<String, Object?> payload) => _page.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1766200000000, 'payload': payload}),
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

WorldSpaceLayout _layout() => WorldSpaceLayout(
  spaceId: 'alice',
  version: 1,
  style: 'modern',
  mainColor: null,
  rooms: const [
    WorldRoomLayout(
      roomId: 'living',
      name: '客厅',
      furniture: [
        WorldFurniturePlacement(
          itemId: 'item-0',
          assetId: 'preset:sofa',
          x: 0,
          y: 0,
          z: 0,
          rotation: 0,
        ),
      ],
    ),
  ],
  updatedAt: _now,
);

Street3DStreet _street() => Street3DStreet(
  spaces: [
    Street3DSpace(
      layout: _layout(),
      slot: 0,
      label: '我的别墅',
      relation: Street3DRelation.self,
    ),
  ],
  people: {'alice': const Street3DPerson('我', Street3DRole.self)},
);

class _InteractSource implements Street3DDoorSource, Street3DHomeSyncSource, Street3DInteractSource {
  @override
  final HomeSyncController homeSync = HomeSyncController();

  final WorldInteractReceipt Function(String action, String objectId)? reply;
  _InteractSource({this.reply});

  @override
  bool get walkAvailable => true;

  @override
  bool get doorAvailable => true;

  @override
  bool get interactAvailable => true;

  @override
  Future<Street3DStreet> loadStreet() async => _street();

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async =>
      const <WorldPresenceRecord>[];

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) async => WorldWalkSnapshot(
    seq: seq,
    record: WorldPresenceRecord(
      residentId: 'alice',
      spaceId: 'street',
      x: 0,
      y: 0,
      z: 0,
      motion: 'idle',
      updatedAt: _now,
    ),
  );

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async => WorldHomeEntry(
    layout: _layout(),
    positions: const [],
    doors: const [],
    epoch: 'ep-capture',
    seq: 4,
    objects: const [
      WorldObjectState(
        objectId: 'furn:seat-1',
        kind: 'seat',
        roomId: 'living',
        revision: 1,
        state: 'available',
        x: 1.5,
        z: 2.5,
        yaw: 0.5,
      ),
      WorldObjectState(
        objectId: 'furn:item-1',
        kind: 'item',
        roomId: 'living',
        revision: 1,
        state: 'placed',
        x: 0.5,
        z: -1.0,
        yaw: 0.0,
      ),
    ],
    layoutVersion: 1,
    generation: 0,
  );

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

  @override
  Future<WorldInteractReceipt> interact({
    required String spaceId,
    required String commandId,
    required String action,
    required String objectId,
    String? slotId,
    int? expectedObjectRevision,
    int? layoutVersion,
    WorldInteractTarget? target,
  }) async {
    final r = reply?.call(action, objectId);
    return r ??
        WorldInteractReceipt(
          commandId: commandId,
          action: action,
          objectId: objectId,
          completed: false,
          reason: 'seat_occupied',
          objectRevision: 2,
          layoutVersion: 1,
        );
  }

  @override
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) async => const WorldInteractHeartbeat(
    claims: <WorldInteractClaim>[],
    layoutVersion: 1,
  );
}

Future<void> _settle(WidgetTester tester, [int turns = 8]) async {
  for (var i = 0; i < turns; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _capture(WidgetTester tester, GlobalKey key, String name) async {
  await _settle(tester);
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 2.0);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final file = File('$_directory/after/$name.png');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!.buffer.asUint8List());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_scenario.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'W5 Flutter After capture requires CAPTURE_* dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  testWidgets('capture W5 after-only scenarios', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // CAPTURE_SCENARIO accepts a comma-separated list.
    for (final scenario in _scenario.split(',')) {
      final key = GlobalKey();
      final surface = _Surface();
      final source = _InteractSource(
        reply: (action, objectId) => switch (scenario) {
          'seat-occupied' => WorldInteractReceipt(
            commandId: 'w5-capture',
            action: action,
            objectId: objectId,
            completed: false,
            reason: 'seat_occupied',
            objectRevision: 2,
            layoutVersion: 1,
          ),
          'place-no-landing' => WorldInteractReceipt(
            commandId: 'w5-capture',
            action: action,
            objectId: objectId,
            completed: false,
            reason: 'out_of_room',
            objectRevision: 2,
            layoutVersion: 1,
          ),
          _ => WorldInteractReceipt(
            commandId: 'w5-capture',
            action: action,
            objectId: objectId,
            completed: false,
            reason: 'seat_occupied',
            objectRevision: 2,
            layoutVersion: 1,
          ),
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: RepaintBoundary(
            key: key,
            child: Street3DScreen(
              source: source,
              surfaceBuilder: (context, onCreated) => _View(onCreated, surface),
              quality: street3dDefaultQuality,
            ),
          ),
        ),
      );
      await tester.pump();
      surface.say('hello', _hello);
      await _settle(tester, 4);
      surface.say('enter-home', {'spaceId': 'alice'});
      await _settle(tester);
      final home = surface.payloads('home').last;
      final controlGen = home['controlGen'];
      if (scenario == 'seat-occupied') {
        surface.say('interact', {
          'requestId': 'req-1',
          'action': 'seat.sit',
          'objectId': 'furn:seat-1',
          'slotId': '0',
          'expectedObjectRevision': 1,
          'layoutVersion': 1,
          'generation': 0,
          'controlGen': controlGen,
        });
        await _capture(tester, key, 'seat-occupied');
      } else if (scenario == 'place-no-landing') {
        surface.say('interact', {
          'requestId': 'req-1',
          'action': 'item.place',
          'objectId': 'furn:item-1',
          'target': {'x': 4.2, 'z': 3.3, 'yaw': 0.0},
          'expectedObjectRevision': 1,
          'layoutVersion': 1,
          'generation': 0,
          'controlGen': controlGen,
        });
        await _capture(tester, key, 'place-no-landing');
      } else {
        fail('unknown CAPTURE_SCENARIO $scenario');
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }
  });
}
