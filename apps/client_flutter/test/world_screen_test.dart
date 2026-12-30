import 'dart:async';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/world_screen.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Model extends ChangeNotifier implements ShellViewModel {
  _Model({this.onboarded = false});
  @override
  bool onboarded;
  @override
  bool busy = false;
  @override
  bool appLockEnabled = false;
  @override
  Object? get ownAiSessionContext => authenticated ? 1 : null;
  @override
  String? connectedAccountId = 'alice';
  @override
  bool get authenticated => connectedAccountId != null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  // v2 shell members (an `implements` double does not inherit the
  // ShellViewModel defaults).
  @override
  bool get reduceMotion => false;
  @override
  Future<void> setReduceMotion(bool value) async {}
  @override
  bool get conversationsLoaded => true;
  @override
  String? get partnerConversationId => null;
}

void main() {
  testWidgets(
    'switching accounts clears villa edits and ignores a late save receipt',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 2800);
      addTearDown(tester.view.reset);
      final model = _Model(onboarded: true);
      final save = Completer<void>();
      Widget app() => MaterialApp(
        home: Scaffold(
          body: WorldScreen(
            model: model,
            onOpenSetup: () {},
            onSaveVilla: ({required String style, String? mainColor}) =>
                save.future,
          ),
        ),
      );
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final forest = find.byKey(const Key('world-villa-style-forest'));
      await tester.tap(forest);
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(forest).selected, isTrue);
      await tester.tap(find.byKey(const Key('world-villa-save')));
      await tester.pump();
      model.connectedAccountId = 'bob';
      await tester.pumpWidget(app());
      save.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(forest).selected, isFalse);
      expect(find.byKey(const Key('world-villa-feedback')), findsNothing);
    },
  );

  testWidgets(
    'the local cover opens no street until requested and shortcuts reach the editors',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final model = _Model(onboarded: true);
      var entered = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: WorldScreen(
              model: model,
              onOpenSetup: () {},
              onOpenStreet: () => entered++,
              onSaveVilla: ({
                required String style,
                String? mainColor,
              }) async {},
              villa: const WorldVillaSummary(style: 'forest'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final cover = tester.widget<Image>(
        find.byKey(const Key('world-home-cover')),
      );
      expect(
        (cover.image as AssetImage).assetName,
        'assets/redesign/home-night.jpg',
      );
      expect(find.byType(Street3DScreen, skipOffstage: false), findsNothing);
      expect(entered, 0);
      await tester.tap(find.text('进入街区'));
      await tester.pumpAndSettle();
      expect(entered, 1);
      await tester.tap(find.byKey(const Key('world-decorate-home')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('world-villa-style-forest')).hitTestable(),
        findsOneWidget,
      );
      await tester.ensureVisible(find.byKey(const Key('world-manage-avatar')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('world-manage-avatar')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('avatar-mode')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'world module is honest about 3D scope and offers setup/perf entries',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 2200);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final model = _Model();
      var setup = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorldScreen(model: model, onOpenSetup: () => setup++),
          ),
        ),
      );
      expect(find.text('世界与形象'), findsOneWidget);
      expect(find.textContaining('Android 使用 WebView'), findsOneWidget);
      expect(find.textContaining('各端本地'), findsOneWidget); // per-device model
      expect(find.byKey(const Key('world-open-perf')), findsOneWidget);
      // Without an injected villa callback the new card stays hidden.
      expect(find.byKey(const Key('world-villa-card')), findsNothing);
      await tester.tap(find.byKey(const Key('world-open-setup')));
      expect(setup, 1);
    },
  );

  testWidgets('app lock prevents native picker handoff', (tester) async {
    final model = _Model(onboarded: true)..appLockEnabled = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(model: model, onOpenSetup: () {}),
        ),
      ),
    );
    final button = tester.widget<OutlinedButton>(
      find.byKey(const Key('live2d-select-zip')),
    );
    expect(button.onPressed, isNull);
    expect(find.textContaining('应用锁已开启'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    model.dispose();
  });

  testWidgets('my villa card saves the selected style and colour', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 4000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    var calls = 0;
    String? savedStyle;
    String? savedColor;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(
            model: model,
            onOpenSetup: () {},
            onSaveVilla: ({required String style, String? mainColor}) async {
              calls += 1;
              savedStyle = style;
              savedColor = mainColor;
            },
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('world-villa-card')), findsOneWidget);
    expect(find.textContaining('还没有保存过'), findsOneWidget);
    await tester.tap(find.byKey(const Key('world-villa-style-forest')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('world-villa-color-暮紫')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('world-villa-save')));
    await tester.pump();
    await tester.pump();
    expect(calls, 1);
    expect(savedStyle, 'forest');
    expect(savedColor, '#8A7BB8');
    expect(find.textContaining('已保存到本机'), findsOneWidget);
  });

  testWidgets('my villa card reflects pending, cache and failure state', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 4000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(
            model: model,
            onOpenSetup: () {},
            onSaveVilla: ({required String style, String? mainColor}) async {},
            villa: WorldVillaSummary(
              style: 'cyber',
              mainColor: '#8A7BB8',
              pendingSync: true,
              cachedAt: DateTime.utc(2026, 11, 30, 3, 25),
              failedNotice: '别墅布局同步冲突，稍后重试',
            ),
          ),
        ),
      ),
    );
    expect(find.text('别墅改动待联网同步。'), findsOneWidget);
    expect(find.textContaining('本机加密缓存'), findsOneWidget);
    expect(find.textContaining('别墅布局同步冲突'), findsOneWidget);
    final chip = tester.widget<ChoiceChip>(
      find.byKey(const Key('world-villa-style-cyber')),
    );
    expect(chip.selected, isTrue);
  });

  testWidgets('onboarded world hides setup button', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 2200);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model(onboarded: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(model: model, onOpenSetup: () {}),
        ),
      ),
    );
    expect(find.byKey(const Key('world-open-setup')), findsNothing);
  });

  testWidgets('world focal block carries the real setup state once', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(model: model, onOpenSetup: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final titleFinder = find.byKey(const Key('world-title'));
    final title = tester.widget<Text>(titleFinder);
    final theme = Theme.of(tester.element(titleFinder));
    // The page has one focal title, in the focal-title style role.
    expect(title.style?.fontSize, theme.textTheme.displaySmall?.fontSize);
    expect(find.text('世界与形象'), findsOneWidget);
    expect(find.byKey(const Key('world-setup-status')), findsOneWidget);
    expect(find.text('未设置'), findsOneWidget);
    expect(find.text('设置形象与房间（可选）'), findsOneWidget);
    // Open sections, not a wall of equal white cards.
    expect(find.byType(Card), findsNothing);
    expect(find.byType(SingleChildScrollView), findsWidgets);
  });

  testWidgets('done world setup reads as a quiet summary', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model(onboarded: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(model: model, onOpenSetup: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('world-setup-status')), findsOneWidget);
    expect(find.text('已设置'), findsOneWidget);
    expect(find.text('形象与房间已设置。'), findsOneWidget);
    expect(find.byKey(const Key('world-open-setup')), findsNothing);
  });

  testWidgets('world entrance is finite and stops on its own', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(model: model, onOpenSetup: () {}),
        ),
      ),
    );
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pumpAndSettle();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('world renders without entrance under reduced motion', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: WorldScreen(model: model, onOpenSetup: () {}),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('世界与形象'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('world page holds at 200% text scale on a phone', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(
            body: WorldScreen(model: model, onOpenSetup: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('设置形象与房间（可选）'));
    expect(find.text('设置形象与房间（可选）'), findsOneWidget);
  });

  testWidgets('villa section states its real sync status', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 4000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _Model();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorldScreen(
            model: model,
            onOpenSetup: () {},
            onSaveVilla: ({required String style, String? mainColor}) async {},
            villa: const WorldVillaSummary(style: 'forest', pendingSync: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('world-villa-status')), findsOneWidget);
    expect(find.text('待同步'), findsOneWidget);
    expect(find.textContaining('当前布局：森林木屋'), findsOneWidget);
  });
}
