import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _AppearanceModel extends ClientRuntime {
  @override
  ThemeMode themeMode = ThemeMode.system;

  @override
  double fontScale = 1;

  @override
  bool reduceMotion = false;

  @override
  String? get connectedAccountId => 'settings-test-owner';

  @override
  bool get online => true;

  @override
  Future<void> setThemeMode(ThemeMode value) async {
    themeMode = value;
    notifyListeners();
  }

  @override
  Future<void> setFontScale(double value) async {
    fontScale = value;
    notifyListeners();
  }

  @override
  Future<void> setReduceMotion(bool value) async {
    reduceMotion = value;
    notifyListeners();
  }
}

Future<void> _pumpSettings(WidgetTester tester, _AppearanceModel model) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) => SettingsScreen(model: model, onBack: () {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  group('settings appearance preview', () {
    testWidgets('the preview reports the real theme and font scale', (
      tester,
    ) async {
      final model = _AppearanceModel()
        ..themeMode = ThemeMode.dark
        ..fontScale = 1.5;
      await _pumpSettings(tester, model);

      expect(
        find.byKey(const Key('settings-appearance-preview')),
        findsOneWidget,
      );
      expect(find.textContaining('当前外观：深色 · 字号 150%'), findsOneWidget);
      expect(find.byKey(const Key('font-scale-preview')), findsOneWidget);
    });

    testWidgets('restore defaults resets theme, font scale and motion', (
      tester,
    ) async {
      final model = _AppearanceModel()
        ..themeMode = ThemeMode.dark
        ..fontScale = 1.5
        ..reduceMotion = true;
      await _pumpSettings(tester, model);

      final restore = find.byKey(const Key('appearance-restore-defaults'));
      await tester.scrollUntilVisible(restore, 200);
      await tester.pumpAndSettle();
      await tester.tap(restore);
      await tester.pumpAndSettle();

      expect(model.themeMode, ThemeMode.system);
      expect(model.fontScale, 1);
      expect(model.reduceMotion, isFalse);
      expect(find.textContaining('当前外观：跟随系统 · 字号 100%'), findsOneWidget);
    });

    testWidgets('notifications are a regular settings group', (tester) async {
      await _pumpSettings(tester, _AppearanceModel());
      final heading = find.text('通知');
      await tester.scrollUntilVisible(heading, 200);
      await tester.pumpAndSettle();
      expect(heading, findsOneWidget);
      expect(find.text('隐藏通知正文'), findsOneWidget);
    });

    testWidgets('200% text at 375dp keeps the appearance controls usable', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(375, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final model = _AppearanceModel();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(375, 844),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: ListenableBuilder(
                listenable: model,
                builder: (context, _) =>
                    SettingsScreen(model: model, onBack: () {}),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final restore = find.byKey(const Key('appearance-restore-defaults'));
      await tester.scrollUntilVisible(restore, 200);
      expect(tester.takeException(), isNull);
      expect(restore, findsOneWidget);
    });
  });

  group('AI model settings', () {
    testWidgets('the current-model summary precedes the 5.8 groups', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: AiConfigEditor(
            resolveProfileId: (_) async => 'profile-1',
            ownedAiAccountIds: const ['ai-1'],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('当前模型'), findsOneWidget);
      expect(find.textContaining('已生效模型与最近更新时间'), findsOneWidget);
      expect(find.textContaining('未读取不代表未配置'), findsOneWidget);

      final summaryY = tester.getTopLeft(find.text('当前模型')).dy;
      final providerY = tester.getTopLeft(find.text('模型与连接')).dy;
      final bindingY = tester.getTopLeft(find.text('使用位置（聊天绑定）')).dy;
      final personaY = tester.getTopLeft(find.text('人格与表达')).dy;
      final memoryY = tester.getTopLeft(find.text('记忆与主动联系')).dy;
      final budgetY = tester.getTopLeft(find.text('用量与预算')).dy;
      expect(summaryY, lessThan(providerY));
      expect(providerY, lessThan(bindingY));
      expect(bindingY, lessThan(personaY));
      expect(personaY, lessThan(memoryY));
      expect(memoryY, lessThan(budgetY));
    });

    testWidgets('200% text keeps the AI model fields reachable', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(375, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(375, 844),
              textScaler: TextScaler.linear(2),
            ),
            child: AiConfigEditor(
              resolveProfileId: (_) async => 'profile-1',
              ownedAiAccountIds: const ['ai-1'],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final budget = find.text('用量与预算');
      await tester.scrollUntilVisible(
        budget,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // The key field is above the budget section; reset the page scroll to the
      // top, then reveal it, so the assertion does not depend on offset.
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .jumpTo(0);
      await tester.pumpAndSettle();
      final keyField = find.byKey(const Key('provider-api-key'));
      await tester.scrollUntilVisible(
        keyField,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      expect(keyField, findsOneWidget);
      expect(tester.widget<TextField>(keyField).obscureText, isTrue);
    });
  });
}
