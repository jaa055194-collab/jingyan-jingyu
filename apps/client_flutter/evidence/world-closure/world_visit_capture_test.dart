// Evidence capture only: renders the production Street3DScreen with the same
// injected source shape as its widget tests, taps a friend villa, and saves a
// real widget raster. It never connects to a host and captures no private data.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime.utc(2026, 12, 6);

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
);

class _Source implements Street3DDataSource {
  @override
  Future<Street3DStreet> loadStreet() async => _street();

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async =>
      const <WorldPresenceRecord>[];
}

class _Surface implements Street3DSurface {
  final _messages = StreamController<String>.broadcast(sync: true);
  final _failures = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );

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
  void dispose() {}

  void say(String type, Map<String, Object?> payload) => _messages.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1, 'payload': payload}),
  );
}

Future<void> _loadCaptureFonts() async {
  final cjk = Platform.environment['CAPTURE_CJK_FONT'];
  final icons = Platform.environment['CAPTURE_ICON_FONT'];
  if (cjk == null || cjk.isEmpty || icons == null || icons.isEmpty) return;
  for (final (family, path) in [
    ('Ahem', cjk),
    ('Roboto', cjk),
    ('MaterialIcons', icons),
  ]) {
    await (FontLoader(family)..addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        ))
        .load();
  }
}

void main() {
  final phase = Platform.environment['CAPTURE_PHASE'] ?? 'after';
  final dir = Platform.environment['CAPTURE_DIR'] ?? '.';
  testWidgets('captures the real friend-villa tap state', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _loadCaptureFonts();
    final surface = _Surface();
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('world-visit-capture'),
        child: MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xff4f8fbf)),
          home: Street3DScreen(
            source: _Source(),
            surfaceBuilder: (context, onCreated) {
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => onCreated(surface),
              );
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );
    surface.say('hello', {
      'v': '1.0',
      'caps': ['tap'],
      'renderer': {'three': 'r160', 'webgl': 2},
    });
    await tester.pump();
    surface.say('ready', {'restored': false, 'spaces': 2, 'residents': 0});
    await tester.pump();
    surface.say('tap', {'kind': 'villa', 'id': 'bob'});
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.byKey(const Key('street3d-start-visit')),
      phase == 'after' ? findsOneWidget : findsNothing,
    );
    if (phase == 'after') {
      final box = tester.renderObject<RenderBox>(
        find.byKey(const Key('street3d-start-visit')),
      );
      final topLeft = box.localToGlobal(Offset.zero);
      // ignore: avoid_print
      print('WORLD_VISIT_BUTTON offset=$topLeft size=${box.size}');
      expect(topLeft.dy, greaterThanOrEqualTo(0));
      expect(topLeft.dy, lessThan(844));
    }
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();

    expect(tester.takeException(), isNull);
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('world-visit-capture')),
    );
    final bytes = await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1.0);
      try {
        expect((image.width, image.height), (390, 844));
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    expect(bytes, isNotNull);
    final file = File(
      '$dir/${phase == 'before' ? 'before' : 'after'}-visit-sheet.png',
    );
    file.writeAsBytesSync(
      bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
    expect(file.existsSync(), isTrue);
    expect(file.lengthSync(), greaterThan(1000));
    // ignore: avoid_print
    print('WORLD_VISIT_CAPTURE ${file.path} bytes=${file.lengthSync()}');
  });
}
