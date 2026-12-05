import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_install_sheet.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';
import 'package:client_flutter/features/plugins/plugin_production_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_production_test_support.dart';
import 'plugin_test_support.dart';

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  // 与 plugin_install_flow_test 同一等待策略：fake 帧推进 + 真实短延时。
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  if (!condition()) throw StateError('UI operation did not complete in 30s');
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _show(
  WidgetTester tester,
  PluginTestRig rig,
  PluginPreparedInstallation prepared,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showInspectedPluginInstallSheet(
              context: context,
              controller: rig.controller,
              prepared: prepared,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unsigned inspection is explicit and needs separate confirmation', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final built = buildTestPluginPackage();
    final prepared = await rig.controller.production.inspectLocal(built.bytes);
    await _show(tester, rig, prepared);

    expect(
      find.byKey(const Key('plugin-signature-unsignedAllowed')),
      findsOneWidget,
    );
    expect(find.text('确认安装未签名插件'), findsOneWidget);
    final buttonBefore = tester.widget<FilledButton>(
      find.byKey(const Key('plugin-confirm-install')),
    );
    expect(buttonBefore.onPressed, isNull);

    await tester.ensureVisible(find.byKey(const Key('plugin-unsigned-ack')));
    await tester.tap(find.byKey(const Key('plugin-unsigned-ack')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('plugin-confirm-install')));
    await tester.tap(find.byKey(const Key('plugin-confirm-install')));
    await _waitFor(tester, () => rig.manager.installed.length == 1);
    expect(rig.manager.installed, hasLength(1));
    expect(await rig.packageFiles.readPackage(built.sha256Hex), built.bytes);
  });

  testWidgets(
    'real trusted signature is visible and invalid signature blocks install',
    (tester) async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      final built = buildTestPluginPackage();
      final signed = await signTestPackage(
        built.bytes,
        'jingyu.demo.plugin',
        '1.0.0',
      );
      rig.controller.configureTrust(trustedKeys: [signed.key]);
      final prepared = await rig.controller.production.inspectLocal(
        built.bytes,
        signatureEnvelope: signed.envelope,
      );
      await _show(tester, rig, prepared);
      expect(
        find.byKey(const Key('plugin-signature-verified')),
        findsOneWidget,
      );
      expect(
        find.textContaining(signed.key.keyId.substring(0, 12)),
        findsOneWidget,
      );

      await tester.ensureVisible(
        find.byKey(const Key('plugin-cancel-install')),
      );
      await tester.tap(find.byKey(const Key('plugin-cancel-install')));
      await tester.pumpAndSettle();
      signed.envelope['signature'] = '00' * 64;
      final rejected = await rig.controller.production.inspectLocal(
        built.bytes,
        signatureEnvelope: signed.envelope,
      );
      await _show(tester, rig, rejected);
      expect(
        find.byKey(const Key('plugin-signature-invalidSignature')),
        findsOneWidget,
      );
      final button = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-confirm-install')),
      );
      expect(button.onPressed, isNull);
      expect(rig.manager.installed, isEmpty);
    },
  );

  testWidgets('inspected update removes the previous package blob', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final oldPackage = buildTestPluginPackage(version: '1.0.0');
    await tester.runAsync(() => rig.install(oldPackage));
    final newPackage = buildTestPluginPackage(version: '1.1.0');
    final prepared = await rig.controller.production.inspectLocal(
      newPackage.bytes,
      update: true,
    );
    await _show(tester, rig, prepared);
    await tester.ensureVisible(find.byKey(const Key('plugin-unsigned-ack')));
    await tester.tap(find.byKey(const Key('plugin-unsigned-ack')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('plugin-confirm-update')));
    await tester.tap(find.byKey(const Key('plugin-confirm-update')));
    await _waitFor(
      tester,
      () =>
          rig.manager.installed.single.version == '1.1.0' &&
          (rig.packageFiles as InMemoryPluginPackageStore).packages[oldPackage
                  .sha256Hex] ==
              null,
    );

    expect(await rig.packageFiles.readPackage(oldPackage.sha256Hex), isNull);
    expect(
      await rig.packageFiles.readPackage(newPackage.sha256Hex),
      newPackage.bytes,
    );
  });

  testWidgets('local signature picker verifies the same already-read package', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final built = buildTestPluginPackage();
    final signed = await signTestPackage(
      built.bytes,
      'jingyu.demo.plugin',
      '1.0.0',
    );
    rig.controller.configureTrust(trustedKeys: [signed.key]);
    rig.nextPick = PickedPluginPackage(
      name: 'signature.json',
      bytes: Uint8List.fromList(utf8.encode(jsonEncode(signed.envelope))),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPluginInstallSheet(
                context: context,
                controller: rig.controller,
                package: pickedPackage(built),
                preview: rig.controller.preview(built.bytes),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('plugin-signature-unsignedAllowed')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('plugin-select-signature')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('plugin-signature-verified')), findsOneWidget);
    expect(rig.manager.installed, isEmpty);
  });
}
