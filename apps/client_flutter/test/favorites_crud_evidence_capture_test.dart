import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Headless Before/After evidence for the favorites CRUD slice. Evidence
/// tooling, not a normal test: without its --dart-define values it skips.
///
/// Run with:
///   flutter test --no-pub test/favorites_crud_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=apps/client_flutter/evidence/favorites-crud \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=FLUTTER_ROOT/bin/cache/artifacts/material_fonts/materialicons-regular.otf
///
/// The same script runs on the baseline revision for the `before` images; it
/// only captures what exists, so a missing control simply yields no shot.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _captureFontFamily = 'CaptureCJK';
const _boundary = Key('favorites-capture-boundary');

const _rows = <Map<String, Object?>>[
  {
    'id': 'fav-1',
    'kind': 'text',
    'messageId': null,
    'conversationId': null,
    'title': 'Editorial notes',
    'content': 'A private summary of the captured thread.',
    'tags': ['review', 'work'],
    'note': 'private note',
    'createdAt': '2026-11-20T10:11:12.000Z',
  },
  {
    'id': 'fav-2',
    'kind': 'link',
    'messageId': null,
    'conversationId': null,
    'title': 'Reference link',
    'content': 'https://fixture.invalid/private',
    'tags': null,
    'note': null,
    'createdAt': '2026-11-21T08:00:00.000Z',
  },
];

class _Connection extends HostConnection {
  _Connection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async => {'favorites': _rows};

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => switch (method) {
    'POST' => {'id': 'fav-new', 'kind': 'text', 'title': body?['title']},
    'DELETE' => {'removed': true},
    _ => {
      'id': path.split('/').last,
      'tags': body?['tags'],
      'note': body?['note'],
    },
  };
}

class _Runtime extends ClientRuntime {
  _Runtime(HostConnection fixture) {
    connection = fixture;
  }

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  int? get ownAiSessionContext => authenticated ? 1 : null;
  @override
  bool get locked => false;
}

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

Future<void> _settle(WidgetTester tester) async {
  // A focused TextField blinks forever, so pumpAndSettle never returns here.
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _capture(WidgetTester tester, String name) async {
  await _settle(tester);
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_boundary));
  final image = await boundary.toImage(pixelRatio: 1.0);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  final dir = Directory(_directory);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  File('${dir.path}/$_mode-$name.png').writeAsBytesSync(
    data!.buffer.asUint8List(),
  );
}

Future<void> _tapIfPresent(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) return;
  await tester.tap(finder);
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty || _cjk.isEmpty || _icons.isEmpty) {
    test('favorites CRUD evidence capture (opt-in)', () {}, skip: true);
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('favorites list and CRUD controls', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = buildAppTheme(Brightness.light);
    final runtime = _Runtime(_Connection());
    addTearDown(runtime.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme.copyWith(
          textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
        ),
        home: RepaintBoundary(
          key: _boundary,
          child: WhaleChatApp(model: runtime),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tapIfPresent(tester, find.byKey(const Key('open-favorites')));
    await _tapIfPresent(tester, find.byKey(const Key('load-favorites')));
    await _capture(tester, 'favorites-list');
  });
}
