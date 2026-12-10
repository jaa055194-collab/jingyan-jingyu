import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/splash/splash_video_controller.dart';
import 'package:client_flutter/features/splash/splash_video_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

void main() {
  group('SplashVideoController', () {
    testWidgets('a tap before the film has ended does not enter', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final controller = SplashVideoController();
      addTearDown(controller.dispose);

      expect(controller.ended, isFalse);
      expect(controller.tap(), isFalse);
    });

    testWidgets('a tap after the film has ended enters, and only once', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final controller = SplashVideoController();
      addTearDown(controller.dispose);

      controller.mainEnded();
      expect(controller.ended, isTrue);
      expect(controller.tap(), isTrue);
      expect(controller.tap(), isFalse);
    });

    testWidgets('the hint waits six seconds after the film has ended', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final controller = SplashVideoController();
      addTearDown(controller.dispose);

      controller.mainEnded();
      await tester.pump(const Duration(seconds: 5));
      expect(controller.hintVisible, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.hintVisible, isTrue);
    });

    testWidgets('a film that cannot play lets the user in at once', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final controller = SplashVideoController();
      addTearDown(controller.dispose);

      controller.fail();
      expect(controller.failed, isTrue);
      expect(controller.tap(), isTrue);
    });

    testWidgets('a film that never reports its end lets the user in anyway', (
      tester,
    ) async {
      await tester.pumpWidget(const SizedBox());
      final controller = SplashVideoController(
        safetyLimit: const Duration(seconds: 20),
      );
      addTearDown(controller.dispose);

      await tester.pump(const Duration(seconds: 19));
      expect(controller.tap(), isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.tap(), isTrue);
    });
  });

  group('SplashVideoScreen', () {
    Widget app(SplashVideoController controller, VoidCallback onEnter) =>
        MaterialApp(
          home: SplashVideoScreen(
            controller: controller,
            onEnter: onEnter,
            videoBuilder: (context, onCreated) =>
                const ColoredBox(color: Color(0xFF102030)),
          ),
        );

    double hintOpacity(WidgetTester tester) => tester
        .widget<AnimatedOpacity>(find.byKey(const Key('splash-hint')))
        .opacity;

    testWidgets('the hint stays invisible until the film has ended and six '
        'seconds have passed', (tester) async {
      final controller = SplashVideoController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, () {}));

      expect(hintOpacity(tester), 0);
      controller.mainEnded();
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(milliseconds: 500));
      expect(hintOpacity(tester), 1);
    });

    testWidgets('a tap before the film has ended does nothing; after it, it '
        'enters once', (tester) async {
      var entered = 0;
      final controller = SplashVideoController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, () => entered++));

      await tester.tap(find.byType(SplashVideoScreen));
      expect(entered, 0);

      controller.mainEnded();
      await tester.pump();
      await tester.tap(find.byType(SplashVideoScreen));
      expect(entered, 1);

      await tester.tap(find.byType(SplashVideoScreen));
      expect(entered, 1);
    });

    testWidgets('a film that cannot play shows the wordmark and lets the user '
        'in', (tester) async {
      var entered = 0;
      final controller = SplashVideoController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, () => entered++));

      controller.fail();
      await tester.pump();
      expect(find.text('鲸言鲸语'), findsOneWidget);

      await tester.tap(find.byType(SplashVideoScreen));
      expect(entered, 1);
    });
  });

  group('shell gate', () {
    testWidgets('the film comes first until it has been played once', (
      tester,
    ) async {
      final model = TestShellModel()..splashVideoSeen = false;
      await tester.pumpWidget(
        WhaleChatApp(
          model: model,
          showSplashFilm: true,
          splashBuilder: (onEnter) =>
              TextButton(onPressed: onEnter, child: const Text('film')),
        ),
      );
      await tester.pump();

      expect(find.text('film'), findsOneWidget);
      expect(find.byType(ShellSplash), findsNothing);

      await tester.tap(find.text('film'));
      await tester.pumpAndSettle();
      expect(model.splashVideoSeen, isTrue);
      expect(find.text('film'), findsNothing);
    });

    testWidgets('a model that has played the film starts without it', (
      tester,
    ) async {
      final model = TestShellModel();
      await tester.pumpWidget(
        WhaleChatApp(
          model: model,
          showSplashFilm: true,
          splashBuilder: (onEnter) => const Text('film'),
        ),
      );
      await tester.pump();

      expect(find.text('film'), findsNothing);
    });

    testWidgets('without the entry flag the film never shows', (tester) async {
      final model = TestShellModel()..splashVideoSeen = false;
      await tester.pumpWidget(
        WhaleChatApp(
          model: model,
          splashBuilder: (onEnter) => const Text('film'),
        ),
      );
      await tester.pump();

      expect(find.text('film'), findsNothing);
    });

    testWidgets('the film waits for start-up, which loads the played flag', (
      tester,
    ) async {
      final model = TestShellModel()
        ..ready = false
        ..splashVideoSeen = false;
      await tester.pumpWidget(
        WhaleChatApp(
          model: model,
          showSplashFilm: true,
          splashBuilder: (onEnter) => const Text('film'),
        ),
      );
      await tester.pump();
      expect(find.byType(ShellSplash), findsOneWidget);
      expect(find.text('film'), findsNothing);

      model.ready = true;
      model.notifyListeners();
      await tester.pump();
      expect(find.byType(ShellSplash), findsNothing);
      expect(find.text('film'), findsOneWidget);
    });

    testWidgets('once started, the film stays while a system dialog is in '
        'front', (tester) async {
      final model = TestShellModel()..splashVideoSeen = false;
      await tester.pumpWidget(
        WhaleChatApp(
          model: model,
          showSplashFilm: true,
          splashBuilder: (onEnter) => const Text('film'),
        ),
      );
      await tester.pump();
      expect(find.text('film'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      await tester.pump();
      expect(find.text('film'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      await tester.pump();
      expect(find.text('film'), findsOneWidget);
    });
  });
}
