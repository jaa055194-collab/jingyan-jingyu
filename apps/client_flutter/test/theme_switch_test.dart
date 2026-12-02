import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _ThemeModel extends TestShellModel {
  _ThemeModel() {
    connectedAccountId = 'owner';
    chatEntered = true;
    onboarded = true;
    ready = true;
    online = true;
  }

  @override
  Future<void> setThemeMode(ThemeMode value) async {
    themeMode = value;
    notifyListeners();
  }
}

void main() {
  testWidgets('the background switch reaches the new palette within two '
      'frames instead of a 200 ms transition', (tester) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _ThemeModel();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();

    await model.setThemeMode(ThemeMode.dark);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    // The palette is applied by this frame; a 200 ms theme transition would
    // still be interpolating the old and new colour schemes here.
    final context = tester.element(find.byType(Scaffold).first);
    expect(Theme.of(context).brightness, Brightness.dark);

    // No theme wrapper is still configured to animate a palette change. The
    // framework's own text-style transitions are not covered by this gate.
    final durations = tester
        .widgetList<AnimatedTheme>(find.byType(AnimatedTheme))
        .map((theme) => theme.duration)
        .toSet();
    expect(durations, everyElement(Duration.zero));
  });
}
