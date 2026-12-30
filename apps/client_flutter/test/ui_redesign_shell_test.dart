import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/my/my_screen.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/features/space/space_screen.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _AppearanceModel extends TestShellModel {
  JyPalettePreset preset = JyPalettePreset.almondTea;

  @override
  JyPalettePreset get palettePreset => preset;

  @override
  Future<void> setPalettePreset(JyPalettePreset value) async {
    preset = value;
    notifyListeners();
  }
}

class _ResumeModel extends TestShellModel {
  _ResumeModel() {
    connectedAccountId = 'owner';
    online = true;
  }
  String? target = 'a';
  int clears = 0;
  @override
  String? takeStartupConversation() {
    final value = target;
    target = null;
    return value;
  }

  @override
  Future<void> forgetStartupConversation() async {
    clears++;
  }
}

void main() {
  testWidgets(
    'restore an authorized conversation once and remember explicit back',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final model = _ResumeModel();
      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(model.clears, 1);
      model.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsNothing);
      expect(find.text('空间'), findsOneWidget);
    },
  );

  testWidgets('a shortcut above the shell closes on account change', (
    tester,
  ) async {
    final model = _ResumeModel()..target = null;
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-open-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('当前未连接宿主，无法读取收件箱。'), findsOneWidget);
    model.connectedAccountId = 'new-owner';
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('当前未连接宿主，无法读取收件箱。'), findsNothing);
    expect(find.byKey(const Key('chat-open-inbox')), findsOneWidget);
  });

  testWidgets('redesigned shell exposes four durable destinations', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(WhaleChatApp(model: TestShellModel()));
    await tester.pumpAndSettle();

    for (final label in ['聊天', '空间', '世界', '我的']) {
      expect(find.text(label), findsWidgets);
    }
    expect(find.text('AI'), findsOneWidget);
    expect(find.text('联系人'), findsOneWidget);
    expect(find.text('动态'), findsOneWidget);
    expect(find.text('收件箱'), findsOneWidget);

    await tester.tap(find.text('空间').last);
    await tester.pumpAndSettle();
    expect(find.byType(SpaceScreen), findsOneWidget);
    expect(find.byKey(const Key('space-title')), findsOneWidget);
    expect(find.byType(MomentsScreen), findsOneWidget);

    await tester.tap(find.text('我的').last);
    await tester.pumpAndSettle();
    expect(find.byType(MyScreen), findsOneWidget);
    expect(find.text('我的伙伴'), findsOneWidget);
    expect(find.text('记忆与陪伴'), findsOneWidget);
    double arrowX(String key) => tester
        .getCenter(
          find.descendant(
            of: find.byKey(Key(key)),
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
        )
        .dx;
    expect(arrowX('my-open-appearance'), arrowX('my-open-notifications'));
    expect(find.text('联系人'), findsOneWidget);
    expect(find.text('收件箱'), findsOneWidget);
  });

  testWidgets(
    'new installs use almond tea while appearance remains adjustable',
    (tester) async {
      await tester.pumpWidget(WhaleChatApp(model: _AppearanceModel()));
      await tester.pumpAndSettle();

      expect(
        JyPalette.of(tester.element(find.byType(Scaffold))).canvas,
        JyPalette.almondTea.canvas,
      );
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      final seaSalt = find.byKey(const Key('appearance-palette-sea_salt'));
      await tester.scrollUntilVisible(seaSalt, 240);
      await tester.tap(seaSalt);
      await tester.pumpAndSettle();
      expect(
        JyPalette.of(tester.element(find.byType(SettingsScreen))).canvas,
        JyPalette.seaSalt.canvas,
      );
      expect(find.text('海盐白'), findsOneWidget);
    },
  );
}
