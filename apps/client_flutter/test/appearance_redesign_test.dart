import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture;
import 'ui_test.dart' show TestShellModel;

class _Model extends TestShellModel {
  @override
  JyPalettePreset palettePreset = JyPalettePreset.almondTea;

  @override
  Color? customAccent;

  @override
  Future<void> setPalettePreset(JyPalettePreset value) async {
    palettePreset = value;
    notifyListeners();
  }

  @override
  Future<void> setCustomAccent(Color value) async {
    customAccent = value;
    notifyListeners();
  }
}

double _contrast(Color a, Color b) {
  final first = a.computeLuminance() + 0.05;
  final second = b.computeLuminance() + 0.05;
  return first > second ? first / second : second / first;
}

Future<_Model> _pump(WidgetTester tester) async {
  final model = _Model();
  await tester.pumpWidget(
    ListenableBuilder(
      listenable: model,
      builder: (_, _) => MaterialApp(
        theme: buildPresetAppTheme(
          Brightness.light,
          model.palettePreset,
          customAccent: model.customAccent,
        ),
        darkTheme: buildPresetAppTheme(
          Brightness.dark,
          model.palettePreset,
          customAccent: model.customAccent,
        ),
        themeMode: model.themeMode,
        themeAnimationDuration: Duration.zero,
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () =>
                      SettingsScreen.openAppearance(context, model),
                  child: const Text('appearance'),
                ),
                TextButton(
                  onPressed: () =>
                      SettingsScreen.openNotifications(context, model),
                  child: const Text('notifications'),
                ),
                TextButton(
                  onPressed: () => SettingsScreen.openPrivacy(context, model),
                  child: const Text('privacy'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'legacy dark appearance, font and motion survive migration and restart',
    () async {
      final fixture = await Fixture.create();
      addTearDown(fixture.cleanup);
      final legacy = File('${fixture.root.path}/client.json');
      await legacy.writeAsString(
        jsonEncode({
          'preferences': {
            'theme': 'dark',
            'fontScale': 1.25,
            'reduceMotion': true,
          },
        }),
      );
      final runtime = ClientRuntime();
      await runtime.initialize();
      expect(runtime.themeMode, ThemeMode.dark);
      expect(runtime.fontScale, 1.25);
      expect(runtime.reduceMotion, isTrue);
      expect(
        JyPalette.resolve(Brightness.dark, runtime.palettePreset),
        JyPalette.deepSea,
      );
      await runtime.setPalettePreset(JyPalettePreset.custom);
      await runtime.setCustomAccent(const Color(0xFF456789));
      expect(runtime.error, isNull);
      runtime.dispose();
      final reopened = ClientRuntime();
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.themeMode, ThemeMode.dark);
      expect(reopened.fontScale, 1.25);
      expect(reopened.reduceMotion, isTrue);
      expect(reopened.palettePreset, JyPalettePreset.custom);
      expect(reopened.customAccent, const Color(0xFF456789));
    },
  );

  test(
    'all appearance choices keep text and actions readable on every surface',
    () {
      const samples = [
        Color(0x00000000),
        Color(0xFFFFFFFF),
        Color(0xFF777777),
        Color(0xFF00FF00),
        Color(0xFF142E40),
        Color(0xFFEE84F0),
        Color(0xFFAD6514),
        Color(0xFF146C60),
        Color(0xFF7356A8),
      ];
      for (final brightness in Brightness.values) {
        for (final preset in JyPalettePreset.values) {
          for (final accent in samples) {
            final p = JyPalette.resolve(
              brightness,
              preset,
              customAccent: accent,
            );
            final surfaces = [p.canvas, p.raised, p.slab, p.overlay];
            for (final surface in surfaces) {
              for (final ink in [
                p.text1,
                p.text2,
                p.text3,
                p.signal,
                p.warning,
                p.success,
                p.danger,
              ]) {
                expect(
                  _contrast(ink, surface),
                  greaterThanOrEqualTo(4.5),
                  reason: '$brightness $preset: $ink / $surface',
                );
              }
              expect(_contrast(p.outline, surface), greaterThanOrEqualTo(3));
            }
            expect(_contrast(p.signal, p.onSignal), greaterThanOrEqualTo(4.5));
            expect(
              _contrast(p.signalSoft, p.onSignalSoft),
              greaterThanOrEqualTo(4.5),
            );
            expect(_contrast(p.ember, p.onEmber), greaterThanOrEqualTo(4.5));
          }
        }
      }
    },
  );

  testWidgets(
    'appearance shortcut previews the active palette and respects system night',
    (tester) async {
      final model = await _pump(tester);
      await _tap(tester, find.text('appearance'));
      JyPalette current() =>
          JyPalette.of(tester.element(find.byType(SettingsScreen)));
      expect(current(), JyPalette.almondTea);
      await _tap(tester, find.byKey(const Key('appearance-palette-sea_salt')));
      expect(current(), JyPalette.seaSalt);
      expect(model.themeMode, ThemeMode.system);
      final platform = tester.binding.platformDispatcher;
      addTearDown(platform.clearPlatformBrightnessTestValue);
      platform.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(current(), JyPalette.deepSea);
      expect(model.palettePreset, JyPalettePreset.seaSalt);
      platform.platformBrightnessTestValue = Brightness.light;
      await tester.pumpAndSettle();
      expect(current(), JyPalette.seaSalt);
      await _tap(tester, find.byKey(const Key('appearance-palette-deep_sea')));
      expect(current(), JyPalette.deepSea);
      expect(model.themeMode, ThemeMode.dark);
      final sent = tester.widget<Container>(
        find.byKey(const Key('appearance-message-sent')),
      );
      expect((sent.decoration! as BoxDecoration).color, current().signalSoft);
      await _tap(
        tester,
        find.byKey(const Key('appearance-palette-almond_tea')),
      );
      expect(current(), JyPalette.almondTea);
      expect(model.themeMode, ThemeMode.light);
    },
  );

  testWidgets(
    'custom colour rejects malformed input and applies a readable accent',
    (tester) async {
      final model = await _pump(tester);
      await _tap(tester, find.text('appearance'));
      await _tap(tester, find.byKey(const Key('appearance-palette-custom')));
      await _tap(tester, find.byKey(const Key('appearance-pick-hex')));
      final input = find.byKey(const Key('appearance-hex-value'));
      final save = find.byKey(const Key('appearance-hex-save'));
      await tester.enterText(input, 'FF');
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.enterText(input, '#FAFFFA');
      await tester.pumpAndSettle();
      await _tap(tester, save);
      expect(model.customAccent, const Color(0xFFFAFFFA));
      final palette = JyPalette.of(tester.element(find.byType(SettingsScreen)));
      expect(
        _contrast(palette.signal, palette.canvas),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrast(palette.signal, palette.onSignal),
        greaterThanOrEqualTo(4.5),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'notification and privacy shortcuts share controls and close on lock',
    (tester) async {
      final model = await _pump(tester);
      await _tap(tester, find.text('notifications'));
      expect(find.text('隐藏通知正文'), findsOneWidget);
      expect(find.text('应用锁'), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await _tap(tester, find.text('privacy'));
      expect(find.text('应用锁'), findsOneWidget);
      expect(find.text('设备会话'), findsOneWidget);
      expect(find.text('隐藏通知正文'), findsNothing);
      model.locked = true;
      model.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
