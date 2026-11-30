import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// After-only street evidence: the production `Street3DScreen` receives own-AI
/// presence records that carry the optional life fields (`label`/`status`) added
/// in this phase, and shows her status card above the page surface.
///
/// The 3D page is a WebView and cannot render in the test engine, so the
/// injected fake surface only paints an explicit placeholder and speaks the real
/// page protocol. The Flutter overlay under test is production UI.
///
/// Defines: `CAPTURE_DIR`, `CAPTURE_CJK_FONT`, `CAPTURE_ICON_FONT`.
final _now = DateTime.utc(2026, 11, 30, 1);

class _FixtureSource implements Street3DDataSource {
  _FixtureSource({required this.status, this.label});

  final WorldPresenceStatus status;
  final String? label;

  @override
  Future<Street3DStreet> loadStreet() async => Street3DStreet(
    spaces: [
      Street3DSpace(
        layout: _layout('fixture-owner'),
        slot: 0,
        label: '我的别墅',
        relation: Street3DRelation.self,
      ),
      Street3DSpace(
        layout: _layout('fixture-ai'),
        slot: 1,
        label: '示例 AI',
        relation: Street3DRelation.ownAi,
      ),
    ],
    people: const {
      'fixture-owner': Street3DPerson('我', Street3DRole.self),
      'fixture-ai': Street3DPerson('示例 AI', Street3DRole.ownAi),
    },
  );

  static WorldSpaceLayout _layout(String spaceId) => WorldSpaceLayout(
    spaceId: spaceId,
    version: 1,
    style: 'modern',
    mainColor: '#7FB2C9',
    rooms: const [
      WorldRoomLayout(roomId: 'living', name: '客厅', furniture: []),
    ],
    updatedAt: _now,
  );

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async => [
    WorldPresenceRecord(
      residentId: 'fixture-ai',
      spaceId: 'fixture-owner',
      x: 1.5,
      y: 0,
      z: 2,
      motion: 'idle',
      updatedAt: _now,
      label: label,
      status: status,
    ),
  ];
}

class _FakeSurface implements Street3DSurface {
  final _messages = StreamController<String>();
  final _failures = StreamController<Street3DSurfaceFailure>();

  void hello() {
    _messages.add(
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'payload': {
          'v': '1.0',
          'caps': ['layout', 'presence'],
          'renderer': {'webgl': 2},
        },
      }),
    );
  }

  void ready() {
    _messages.add(
      jsonEncode({
        'v': 1,
        'type': 'ready',
        'payload': {'restored': false, 'spaces': 2, 'residents': 1},
      }),
    );
  }

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => _failures.stream;

  @override
  Future<void> send(String json) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  void dispose() {
    if (!_messages.isClosed) _messages.close();
    if (!_failures.isClosed) _failures.close();
  }
}

class _FakeSurfaceView extends StatefulWidget {
  const _FakeSurfaceView({required this.onCreated});

  final ValueChanged<Street3DSurface> onCreated;

  @override
  State<_FakeSurfaceView> createState() => _FakeSurfaceViewState();
}

class _FakeSurfaceViewState extends State<_FakeSurfaceView> {
  late final _FakeSurface _surface;

  @override
  void initState() {
    super.initState();
    _surface = _FakeSurface();
    widget.onCreated(_surface);
    Timer(const Duration(milliseconds: 20), _surface.hello);
    Timer(const Duration(milliseconds: 80), _surface.ready);
  }

  @override
  void dispose() {
    _surface.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF24303A), Color(0xFF4A5D6B)],
      ),
    ),
    child: Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Text(
          '3D 街区画面（测试注入 surface，非 WebView 渲染）',
          style: TextStyle(color: Color(0xBFFFFFFF), fontSize: 11),
        ),
      ),
    ),
  );
}

Widget _surfaceBuilder(
  BuildContext context,
  ValueChanged<Street3DSurface> onCreated,
) => _FakeSurfaceView(onCreated: onCreated);

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  final cjkBytes = File(cjk).readAsBytesSync();
  final iconBytes = File(icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String path,
) async {
  expect(tester.takeException(), isNull);
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final pixels = await painter.toImage();
    try {
      expect((pixels.width, pixels.height), (390, 844));
      return await pixels.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      pixels.dispose();
    }
  });
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const dir = String.fromEnvironment('CAPTURE_DIR');
  setUpAll(_loadFonts);

  Future<void> pumpStreet(
    WidgetTester tester,
    GlobalKey boundary,
    _FixtureSource source,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: Street3DScreen(
            source: source,
            surfaceBuilder: _surfaceBuilder,
            presenceInterval: const Duration(milliseconds: 100),
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('After: her presence label above the street', (tester) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    final boundary = GlobalKey();
    await pumpStreet(
      tester,
      boundary,
      _FixtureSource(status: WorldPresenceStatus.busy, label: '在家看书'),
    );
    expect(find.byKey(const Key('street3d-her-status')), findsOneWidget);
    expect(find.textContaining('示例 AI'), findsWidgets);
    expect(find.textContaining('在家看书'), findsWidgets);
    expect(find.textContaining('我的别墅'), findsWidgets);
    await _capture(tester, boundary, '$dir/after/street3d-her-status.png');
  });

  testWidgets('After: offline presence shows 离开 without inventing a place', (
    tester,
  ) async {
    expect(dir, isNotEmpty, reason: 'CAPTURE_DIR is required');
    final boundary = GlobalKey();
    await pumpStreet(
      tester,
      boundary,
      _FixtureSource(status: WorldPresenceStatus.offline),
    );
    expect(find.byKey(const Key('street3d-her-status')), findsOneWidget);
    expect(find.textContaining('离开'), findsWidgets);
    await _capture(tester, boundary, '$dir/after/street3d-her-away.png');
  });
}