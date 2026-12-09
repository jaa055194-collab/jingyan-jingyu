import 'dart:io';

import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

/// 应用内更新入口的 Before/After 证据。
///
/// 同一个驱动在基线 revision（Before：设置页没有更新入口）与本 PR revision
/// （After：通用与开发者之间新增"关于 → 应用更新"）上运行；视口、主题、
/// 滚动位置（页底）完全一致。运行方式见本目录 README.md。
class _CaptureModel extends TestShellModel {
  _CaptureModel() {
    connectedAccountId = 'account-a';
  }
}

void main() {
  testWidgets('settings app-update entry before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    expect(font, isNotEmpty);
    expect(icons, isNotEmpty);
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _CaptureModel();
    addTearDown(model.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: SafeArea(
              child: ListenableBuilder(
                listenable: model,
                builder: (context, child) =>
                    SettingsScreen(model: model, onBack: () {}),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 两个 revision 都滚到页底，框住同一段区域（通用 → 开发者）。
    final scrollable = find
        .descendant(of: find.byKey(boundary), matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    var rounds = 0;
    while ((position.pixels - position.maxScrollExtent).abs() >= 1 &&
        rounds < 12) {
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      rounds++;
    }
    expect((position.pixels - position.maxScrollExtent).abs(), lessThan(1));
    expect(tester.takeException(), isNull);
    if (stage == 'after') {
      expect(find.byKey(const Key('open-app-update')), findsOneWidget);
    } else {
      expect(find.byKey(const Key('open-app-update')), findsNothing);
    }
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('app-update-settings-$stage.png'),
    );
  });
}
