import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/ui/jy_error_guard.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A navigator observer whose `didPush` callback fails once armed. The throw
/// happens inside the Navigator's locked history update, the same window in
/// which a route's `didChangeNext`/`didComplete`/`dispose` runs. Without the
/// guard, that escape leaves `NavigatorState._debugLocked` set and the next
/// navigation or build fails with `!_debugLocked` (the whole-app red screen).
class _FailingObserver extends NavigatorObserver {
  bool armed = false;

  void _advance() {
    if (!armed) return;
    guardObserverCallback('navigator observer callback', () {
      throw StateError('injected observer failure');
    });
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _advance();
}

/// A route without a transition animation, so a test never leaves a running
/// ticker or performance-mode request behind when it tears the tree down.
class _InstantRoute extends MaterialPageRoute<void> {
  _InstantRoute(String label)
    : super(builder: (_) => Scaffold(body: Center(child: Text(label))));

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;
}

/// With these defines the file also writes the "after" evidence for the
/// whole-app red screen: the same failing observer callback, with the guard,
/// at the reporting device's screen size. Without them only the regression
/// test runs.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _captureFontFamily = 'CaptureCJK';

Future<void> _loadFonts() async {
  final bytes = File(_cjk).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
  }
}

void main() {
  final capture = _mode.isNotEmpty &&
      _directory.isNotEmpty &&
      _cjk.isNotEmpty &&
      File(_cjk).existsSync();
  if (capture) setUpAll(_loadFonts);

  testWidgets('the guard reports the failure and keeps the navigator usable', (
    tester,
  ) async {
    final key = GlobalKey<NavigatorState>();
    final observer = _FailingObserver();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        navigatorObservers: [observer],
        home: const Scaffold(body: Text('home')),
      ),
    );
    // The initial route's observer callbacks run during the first build; only
    // failures after that are the ones under test.
    observer.armed = true;
    final navigator = key.currentState!;

    Object? first;
    try {
      navigator.push(_InstantRoute('second'));
      await tester.pump();
    } catch (error) {
      first = error;
    }
    // The failure is reported, not thrown into the route mutation.
    expect(first, isNull);
    observer.armed = false;

    // The navigator is not left locked: the next push works normally.
    Object? second;
    try {
      navigator.push(_InstantRoute('third'));
      await tester.pump();
    } catch (error) {
      second = error;
    }
    expect(second, isNull);

    // The original failure (not a later lock assertion) is what gets reported
    // for diagnosis, and the test consumes that report.
    expect(tester.takeException(), isA<StateError>());
  });

  if (capture) {
    testWidgets('capture $_mode/guard', (tester) async {
      // The reporting device's screen: 1096x2560 physical pixels at 2.66x.
      tester.view.physicalSize = const Size(1096, 2560);
      tester.view.devicePixelRatio = 1096 / 412;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final boundary = GlobalKey();
      final key = GlobalKey<NavigatorState>();
      final observer = _FailingObserver();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            navigatorKey: key,
            navigatorObservers: [observer],
            theme: ThemeData(fontFamily: _captureFontFamily),
            home: const Scaffold(body: Center(child: Text('首页'))),
          ),
        ),
      );
      observer.armed = true;
      // The observer callback fails inside the locked route mutation.
      key.currentState!.push(_InstantRoute('设置'));
      await tester.pump();
      observer.armed = false;
      // The guard reported the failure and the pushed page is on screen.
      expect(tester.takeException(), isA<StateError>());
      await tester.pump();

      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        final image = await render.toImage(pixelRatio: 1096 / 412);
        try {
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      });
      final file = File('$_directory/$_mode/guard.png');
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    });
  }
}
