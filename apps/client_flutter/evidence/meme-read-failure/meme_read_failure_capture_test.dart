import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/brain/meme_library_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Before/after evidence for the 梗库 (meme library) read-failure state.
///
/// This file is evidence tooling, not a normal test: without its
/// `--dart-define` values it registers one skipped test, so an ordinary
/// `flutter test` run stays green.
///
/// The real `MemeLibraryScreen` is rendered with its own host bindings; only
/// the bindings are scripted so the two documented host failure modes can be
/// reproduced deterministically:
///
/// * `not-found`: the host answers 404 for the meme routes, i.e. the deployed
///   host predates FR-47. In the baseline tree the screen collapses this into
///   the generic "暂时无法读取梗库 / 读取宿主失败…" state; the changed tree
///   tells the owner to update the host instead of checking the network.
/// * `unavailable`: the host route exists but the host is down. Both trees show
///   the same transient-failure copy ("暂时无法读取梗库 / 读取宿主失败…"), so the
///   pair must be identical.
///
/// Run with:
///   flutter test --no-pub evidence/meme-read-failure/meme_read_failure_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_SCENARIO=all|not-found|unavailable \
///     --dart-define=CAPTURE_DIR=`apps/client_flutter/evidence/meme-read-failure` \
///     --dart-define=CAPTURE_CJK_FONT=`C:\Windows\Fonts\simhei.ttf` \
///     --dart-define=CAPTURE_ICON_FONT=`<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf`
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _scenario = String.fromEnvironment('CAPTURE_SCENARIO');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

/// Same viewport for every image: a 390x844 phone screen, light theme.
const _viewport = Size(390, 844);

/// The ordered scenario -> file name map. The failure injected into
/// `MemeLibraryScreen.loadMemes` is the same `HostRequestException` the real
/// `HostConnection` raises for the matching HTTP status (the API layer only
/// adds a typed wrapper, which the screen renders identically).
const _scenarios = <String, String>{
  'not-found': 'meme-read-not-found.png',
  'unavailable': 'meme-read-unavailable.png',
};

HostRequestException? _failureFor(String scenario) => switch (scenario) {
  'not-found' => const HostRequestException(
    Failure(FailureCode.notFound, 'host has no meme routes'),
  ),
  'unavailable' => const HostRequestException(
    Failure(FailureCode.unavailable, 'host is down'),
  ),
  _ => null,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _scenario.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  final selected = _scenario == 'all'
      ? _scenarios.keys.toList()
      : <String>[_scenario];
  if (selected.any((scenario) => !_scenarios.containsKey(scenario))) {
    test(
      'evidence capture requires a known scenario',
      () {},
      skip: 'unknown CAPTURE_SCENARIO',
    );
    return;
  }
  setUpAll(_loadFonts);

  for (final scenario in selected) {
    testWidgets('capture the meme read failure for $scenario', (tester) async {
      tester.view.physicalSize = _viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final failure = _failureFor(scenario)!;
      final boundary = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundary,
            child: MemeLibraryScreen(
              loadProfiles: () async => const <MemeAiProfile>[
                MemeAiProfile(id: 'profile', displayName: '小鲸'),
              ],
              loadMemes: (_) async => throw failure,
              loadProposals: (_) async => const [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-library-failed')), findsOneWidget);
      expect(find.byKey(const Key('meme-library-retry')), findsOneWidget);
      debugPrint(
        'capture $_mode/$scenario '
        'size=${tester.view.physicalSize} dpr=${tester.view.devicePixelRatio}',
      );
      await _capture(tester, boundary, scenario);
      expect(tester.takeException(), isNull);
    });
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String scenario,
) async {
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (_viewport.width, _viewport.height));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/${_scenarios[scenario]!}');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}
