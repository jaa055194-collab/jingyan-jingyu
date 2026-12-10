import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_config_screen.dart';
import 'package:client_flutter/features/plugins/plugin_details_screen.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';

BuiltPluginPackage _configurablePackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': 'jingyu.demo.config',
    'name': '配置示例',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const ['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.config.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['config'],
        'configSchema': 'config.schema.json',
      },
    ],
  },
  files: <String, List<int>>{
    'index.html': utf8.encode('<html></html>'),
    'config.schema.json': utf8.encode(
      jsonEncode(<String, Object?>{
        'type': 'object',
        'required': const <String>['greeting'],
        'properties': <String, Object?>{
          'greeting': <String, Object?>{
            'type': 'string',
            'title': '问候语',
            'default': '你好',
            'minLength': 1,
          },
          'limit': <String, Object?>{
            'type': 'integer',
            'title': '次数',
            'default': 1,
            'minimum': 0,
            'maximum': 3,
          },
          'mode': <String, Object?>{
            'type': 'string',
            'title': '模式',
            'default': 'quiet',
            'enum': const <String>['quiet', 'loud'],
          },
          'enabled': <String, Object?>{
            'type': 'boolean',
            'title': '启用问候',
            'default': true,
          },
          'optionalCount': <String, Object?>{
            'type': 'integer',
            'title': '可选计数',
          },
        },
      }),
    ),
  },
);

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  // 保存走真实异步：fake 帧推进 + 真实短延时，避免 runAsync 内假超时。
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

class _BlockingManagerStore extends InMemoryPluginManagerStore {
  Completer<void>? _pending;

  void holdNextSave() => _pending = Completer<void>();

  void releaseSave() {
    _pending?.complete();
    _pending = null;
  }

  @override
  Future<void> save(PluginManagerState state) async {
    final pending = _pending;
    if (pending != null) await pending.future;
    await super.save(state);
  }
}

void main() {
  testWidgets(
    'schema form applies defaults, rejects bad values and saves valid config',
    (tester) async {
      final store = InMemoryPluginManagerStore();
      final rig = PluginTestRig(memory: true, managerStore: store);
      addTearDown(rig.dispose);
      await rig.initialize();
      await tester.runAsync(() => rig.install(_configurablePackage()));

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: PluginConfigScreen(
            controller: rig.controller,
            bundleId: 'jingyu.demo.config',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('问候语'), findsOneWidget);
      expect(find.text('次数'), findsOneWidget);
      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const Key('plugin-config-greeting')),
            )
            .controller!
            .text,
        '你好',
      );
      expect(find.text('安静'), findsOneWidget);
      expect(find.text('启用问候'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('plugin-config-limit')), '4');
      await tester.tap(find.byKey(const Key('plugin-config-save')));
      await _waitFor(
        tester,
        () => find.textContaining('/limit').evaluate().isNotEmpty,
      );
      expect(find.textContaining('/limit'), findsWidgets);
      expect(store.state?.config, isEmpty);

      await tester.enterText(find.byKey(const Key('plugin-config-limit')), '2');
      await tester.drag(
        find.byKey(const Key('plugin-config-list')),
        const Offset(0, -500),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plugin-config-save')));
      await _waitFor(
        tester,
        () => store.state?.config['jingyu.demo.config']?['limit'] == 2,
      );
      expect(find.text('配置已保存'), findsOneWidget);
      expect(store.state?.config['jingyu.demo.config'], <String, Object?>{
        'greeting': '你好',
        'limit': 2,
        'mode': 'quiet',
        'enabled': true,
      });

      final restored = PluginManager(store: store, platform: 'android');
      await restored.restore();
      expect(restored.configFor('jingyu.demo.config')['limit'], 2);
    },
  );

  testWidgets('saving shows the shared reduced-motion busy state', (
    tester,
  ) async {
    final store = _BlockingManagerStore();
    final rig = PluginTestRig(memory: true, managerStore: store);
    addTearDown(rig.dispose);
    await rig.initialize();
    await tester.runAsync(() => rig.install(_configurablePackage()));

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: PluginConfigScreen(
          controller: rig.controller,
          bundleId: 'jingyu.demo.config',
        ),
      ),
    );
    await tester.pumpAndSettle();

    store.holdNextSave();
    await tester.ensureVisible(find.byKey(const Key('plugin-config-enabled')));
    await tester.tap(find.byKey(const Key('plugin-config-enabled')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('plugin-config-save')));
    await tester.pump();
    expect(find.text('正在保存'), findsOneWidget);
    expect(find.byType(JyBusyIndicator), findsOneWidget);
    expect(find.byIcon(Icons.hourglass_empty_rounded), findsOneWidget);

    store.releaseSave();
    await _waitFor(
      tester,
      () => store.state?.config['jingyu.demo.config']?['enabled'] == false,
    );
    expect(find.text('配置已保存'), findsOneWidget);
  });

  testWidgets('work-modes imports separate Markdown skills into each mode', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final schema = {
      'type': 'object',
      'properties': {
        'workPrompt': {'type': 'string', 'title': '工作模式技能', 'default': '默认工作'},
        'developmentPrompt': {
          'type': 'string',
          'title': '开发模式技能',
          'default': '默认开发',
        },
      },
    };
    await tester.runAsync(
      () => rig.install(
        buildPluginPackage(
          manifest: {
            'id': 'jingyu.work_modes',
            'name': '模式与文档',
            'version': '1.0.0',
            'apiVersion': 1,
            'type': 'bundle',
            'platforms': ['android'],
            'plugins': [
              {
                'id': 'jingyu.work_modes.main',
                'runtime': 'webview',
                'entry': 'index.html',
                'configSchema': 'config.schema.json',
              },
            ],
          },
          files: {
            'index.html': utf8.encode('<html></html>'),
            'config.schema.json': utf8.encode(jsonEncode(schema)),
          },
        ),
      ),
    );
    var next = '# 工作\n仅工作使用';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: PluginConfigScreen(
          controller: rig.controller,
          bundleId: 'jingyu.work_modes',
          skillFilePicker: () async => next == '取消'
              ? null
              : (path: 'unused', name: 'SKILL.md', bytes: utf8.encode(next)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('plugin-config-import-work')), findsOneWidget);
    expect(
      find.byKey(const Key('plugin-config-import-development')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('plugin-config-import-work')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('plugin-config-workPrompt')),
          )
          .controller!
          .text,
      next,
    );
    next = '# 开发\n仅开发使用';
    await tester.tap(find.byKey(const Key('plugin-config-import-development')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('plugin-config-developmentPrompt')),
          )
          .controller!
          .text,
      next,
    );
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('plugin-config-workPrompt')),
          )
          .controller!
          .text,
      contains('仅工作使用'),
    );
  });

  testWidgets('details exposes the generated config form', (tester) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await tester.runAsync(() => rig.install(_configurablePackage()));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: PluginDetailsScreen(
          controller: rig.controller,
          bundleId: 'jingyu.demo.config',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const Key('plugin-details-list')),
      const Offset(0, -1400),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('plugin-details-config-jingyu.demo.config')),
    );
    await tester.pumpAndSettle();
    expect(find.text('插件配置'), findsWidgets);
    expect(find.byKey(const Key('plugin-config-save')), findsOneWidget);
  });
}
