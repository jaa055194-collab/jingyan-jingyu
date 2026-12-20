// R3/W5 Flutter UI evidence capture — shared Before/After driver.
//
// This driver deliberately uses ONLY APIs that already exist on the baseline
// tree (87142df4), so the exact same file runs against both trees:
//   * baseline: flutter test --no-pub evidence/r3/batch2/W5/flutter/scripts/w5_capture_test.dart
//   * after:    same file, same defines, same scenario.
// It mounts the production `Street3DScreen` / `OfflineHomeScreen` widget with a
// synthetic source and a fake WebView surface (the 3D canvas itself is NOT
// rendered by the widget engine), at 390x844 logical / DPR 2 / light theme.
//
// Scenarios (CAPTURE_SCENARIO):
//   friend-interior     page asks to enter a friend's home (bob)
//   visit-denied        host denies entry with reason host_absent
//   frozen-disconnect   own interior frozen by host; page sends an interact
//   offline-readonly    cache-only OfflineHomeScreen
//   seat-occupied       own interior; page sends seat.sit (baseline has no
//                       interaction path; used only as the Before scene)
//
// Run with:
//   flutter test --no-pub evidence/r3/batch2/W5/flutter/scripts/w5_capture_test.dart \
//     --dart-define=CAPTURE_MODE=before|after \
//     --dart-define=CAPTURE_SCENARIO=<scenario> \
//     --dart-define=CAPTURE_DIR=evidence/r3/batch2/W5/flutter \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/features/world/offline_home_screen.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_quality.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _mode = String.fromEnvironment('CAPTURE_MODE');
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
  final _failures = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];

  @override
  Stream<String> get messages => _page.stream;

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
  void dispose() {}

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

WorldSpaceLayout _layout(String id, String name) =>
    WorldSpaceLayout(
      spaceId: id,
      version: 1,
      style: 'modern',
      mainColor: null,
      rooms: [
        WorldRoomLayout(
          roomId: 'living',
          name: name,
          furniture: const [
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

Street3DStreet _street({bool withFriend = false}) => Street3DStreet(
  spaces: [
    Street3DSpace(
      layout: _layout('alice', '客厅'),
      slot: 0,
      label: '我的别墅',
      relation: Street3DRelation.self,
    ),
    if (withFriend)
      Street3DSpace(
        layout: _layout('bob', '客厅'),
        slot: 1,
        label: '阿青',
        relation: Street3DRelation.friend,
      ),
  ],
  people: {
    'alice': const Street3DPerson('我', Street3DRole.self),
    if (withFriend) 'bob': const Street3DPerson('阿青', Street3DRole.friend),
  },
);

/// Synthetic online source (baseline-compatible): street + host-authoritative
/// enter/doors + home sync. New W5 interaction messages are intentionally not
/// implemented here so this file compiles and runs on the baseline tree.
class _Source
    implements Street3DDoorSource, Street3DHomeSyncSource {
  _Source(this.street, this.layouts, {this.enterError});

  final Street3DStreet street;
  final Map<String, WorldSpaceLayout> layouts;
  final Object? enterError;

  @override
  final HomeSyncController homeSync = HomeSyncController();

  @override
  bool get walkAvailable => true;

  @override
  bool get doorAvailable => true;

  @override
  Future<Street3DStreet> loadStreet() async => street;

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
  }) async {
    final error = enterError;
    if (error != null) throw error;
    return WorldHomeEntry(
      layout: layouts[spaceId] ?? layouts['alice']!,
      positions: const [],
      doors: const [],
      epoch: 'ep-capture',
      seq: 4,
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

class _MemoryPersistence implements ClientPersistence {
  @override
  Future<Map<String, Object?>?> read() async => null;

  @override
  Future<void> write(Map<String, Object?> value) async {}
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
  final file = File('$_directory/$_mode/$name.png');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!.buffer.asUint8List());
}

Future<_Surface> _mountStreet(
  WidgetTester tester,
  GlobalKey key,
  Street3DScreen screen,
  _Surface surface,
) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      home: RepaintBoundary(key: key, child: screen),
    ),
  );
  await tester.pump();
  surface.say('hello', _hello);
  await _settle(tester, 4);
  surface.say('ready', {'restored': false, 'spaces': 2, 'residents': 0});
  await _settle(tester, 2);
  return surface;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _scenario.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'W5 Flutter capture requires CAPTURE_* dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  testWidgets('capture W5 shared scenarios ($_mode)', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // CAPTURE_SCENARIO accepts a comma-separated list so one Flutter startup
    // captures every shared scenario in the same process/viewport/theme.
    for (final scenario in _scenario.split(',')) {
      final key = GlobalKey();
      final surface = _Surface();
      await _runScenario(tester, key, surface, scenario);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }
  });
}

Future<void> _runScenario(
  WidgetTester tester,
  GlobalKey key,
  _Surface surface,
  String scenario,
) async {
  switch (scenario) {
      case 'friend-interior':
        final source = _Source(_street(withFriend: true), {
          'alice': _layout('alice', '客厅'),
          'bob': _layout('bob', '客厅'),
        });
        await _mountStreet(
          tester,
          key,
          Street3DScreen(
            source: source,
            surfaceBuilder: (context, onCreated) =>
                _View(onCreated, surface),
            quality: street3dDefaultQuality,
          ),
          surface,
        );
        // The page asks to enter the friend's home after the host authorized it.
        surface.say('enter-home', {'spaceId': 'bob'});
        await _capture(tester, key, 'friend-interior');
      case 'visit-denied':
        final source = _Source(
          _street(withFriend: true),
          {'alice': _layout('alice', '客厅'), 'bob': _layout('bob', '客厅')},
          enterError: const HostRequestException(
            Failure(
              FailureCode.forbidden,
              'host_absent',
              details: {'reason': 'host_absent'},
            ),
          ),
        );
        await _mountStreet(
          tester,
          key,
          Street3DScreen(
            source: source,
            surfaceBuilder: (context, onCreated) =>
                _View(onCreated, surface),
            quality: street3dDefaultQuality,
          ),
          surface,
        );
        surface.say('enter-home', {'spaceId': 'bob'});
        await _capture(tester, key, 'visit-denied');
      case 'frozen-disconnect':
        final source = _Source(_street(), {'alice': _layout('alice', '客厅')});
        await _mountStreet(
          tester,
          key,
          Street3DScreen(
            source: source,
            surfaceBuilder: (context, onCreated) =>
                _View(onCreated, surface),
            quality: street3dDefaultQuality,
          ),
          surface,
        );
        surface.say('enter-home', {'spaceId': 'alice'});
        await _settle(tester);
        // Host freezes the interior (connection lost / host offline snapshot).
        source.homeSync.acceptSnapshot({
          'spaceId': 'alice',
          'epoch': 'ep-capture',
          'seq': 5,
          'tServer': 1005,
          'full': true,
          'home': true,
          'residents': const <Object?>[],
          'doors': const <Object?>[],
          'frozen': true,
          'frozenSince': 1000,
        });
        await _settle(tester);
        // The page still tries one fixed action while the interior is frozen.
        surface.say('interact', {
          'requestId': 'req-1',
          'action': 'light.toggle',
          'objectId': 'light:living:ceiling',
        });
        await _capture(tester, key, 'frozen-disconnect');
      case 'seat-occupied':
        // Before-only scene: baseline has no interaction path, so the same page
        // request is ignored and the interior is shown without any hint.
        final source = _Source(_street(), {'alice': _layout('alice', '客厅')});
        await _mountStreet(
          tester,
          key,
          Street3DScreen(
            source: source,
            surfaceBuilder: (context, onCreated) =>
                _View(onCreated, surface),
            quality: street3dDefaultQuality,
          ),
          surface,
        );
        surface.say('enter-home', {'spaceId': 'alice'});
        await _settle(tester);
        surface.say('interact', {
          'requestId': 'req-1',
          'action': 'seat.sit',
          'objectId': 'furn:seat-1',
          'slotId': '0',
          'expectedObjectRevision': 1,
          'layoutVersion': 1,
          'generation': 0,
        });
        await _capture(tester, key, 'seat-occupied');
      case 'offline-readonly':
        final repository = OfflineHomeRepository(
          storage: _MemoryPersistence(),
          selfId: 'alice',
          ownAis: const [],
        );
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(Brightness.light),
            home: RepaintBoundary(
              key: key,
              child: OfflineHomeScreen(
                repository: repository,
                surfaceBuilder: (context, onCreated) =>
                    _View(onCreated, surface),
                quality: street3dDefaultQuality,
              ),
            ),
          ),
        );
        await tester.pump();
        surface.say('hello', _hello);
        await _settle(tester, 3);
        surface.say('ready', {'restored': false, 'spaces': 1, 'residents': 0});
        await _capture(tester, key, 'offline-readonly');
      default:
        fail('unknown CAPTURE_SCENARIO $scenario');
  }
}

