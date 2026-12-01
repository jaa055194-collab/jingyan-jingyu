import 'package:client_flutter/features/plugins/plugin_details_screen.dart';
import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';

void main() {
  testWidgets('enabled WebView plugin exposes the run action', (tester) async {
    final rig = PluginTestRig(memory: true, runtimeSupported: true);
    addTearDown(rig.dispose);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    await rig.initialize();
    await tester.runAsync(() => rig.install(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.notes',
        name: '便签面板',
        version: '1.2.0',
        permissions: const ['storage', 'ui.chrome'],
        slots: const ['page.plugin'],
      ),
    ));

    await tester.pumpWidget(
      MaterialApp(
        home: PluginDetailsScreen(
          controller: rig.controller,
          bundleId: 'jingyu.demo.notes',
        ),
      ),
    );
    await tester.pumpAndSettle();

    final run = find.byKey(const Key('plugin-details-run-jingyu.demo.notes'));
    expect(run, findsOneWidget);
    await tester.ensureVisible(run);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(run);
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (find.byType(PluginPageScreen).evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 16));
        await Future<void>.delayed(const Duration(milliseconds: 12));
      }
    });
    await tester.pumpAndSettle();

    expect(find.byType(PluginPageScreen), findsOneWidget);
    expect(find.byKey(const Key('plugin-page-unsupported')), findsOneWidget);
  });
}
