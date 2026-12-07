import 'dart:io';

import 'package:client_flutter/features/plugins/plugin_document.dart';
import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/services.dart';
import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

PluginPageTarget _target() {
  final bundle = PluginBundle.fromJson(<String, Object?>{
    'id': 'jingyu.demo.plugin',
    'name': '演示插件',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const <String>['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.plugin.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['host', 'ui.chrome'],
      },
    ],
  });
  final entry = LoadedPluginEntry(
    id: 'jingyu.demo.plugin.main',
    runtime: PluginRuntime.webview,
    entry: 'index.html',
    permissions: const <String>{'host', 'ui.chrome'},
  );
  final loaded = LoadedPluginBundle(
    bundle: bundle,
    files: <String, Uint8List>{
      'index.html': Uint8List.fromList('<html></html>'.codeUnits),
    },
    sha256Hex: 'a' * 64,
    entries: <LoadedPluginEntry>[entry],
  );
  final installed = InstalledPluginBundle(
    bundleId: bundle.id,
    name: bundle.name,
    version: bundle.version.toString(),
    entries: <LoadedPluginEntry>[entry],
    sha256Hex: 'a' * 64,
    source: PluginInstallSource.imported,
    installedAt: DateTime.utc(2026, 12, 1),
    enabled: true,
    grantedPermissions: const <String>{'host', 'ui.chrome'},
  );
  return PluginPageTarget(
    bundle: installed,
    loaded: loaded,
    entry: entry,
    launch: PluginWebLaunch.forEntry(bundle: loaded, entry: entry),
    stagedRoot: Directory.systemTemp,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('shows an honest unsupported state outside Android', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: PluginPageScreen(target: _target())),
    );

    expect(find.text('演示插件'), findsOneWidget);
    expect(find.byKey(const Key('plugin-page-unsupported')), findsOneWidget);
    expect(find.textContaining('Android'), findsOneWidget);
  });

  group('document saving', () {
    const docxMime =
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    const xlsxMime =
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativePlatform.channel, null);
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativePlatform.channel, null);
    });

    test(
      'NativePlatform saveDocumentFile sends the OOXML bytes and MIME',
      () async {
        late MethodCall seen;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativePlatform.channel, (call) async {
              seen = call;
              return <String, Object?>{'name': 'book.xlsx', 'bytes': 4};
            });

        final saved = await NativePlatform().saveDocumentFile(
          suggestedName: 'book.xlsx',
          bytes: const <int>[0x50, 0x4b, 0x03, 0x04],
          mime: xlsxMime,
        );

        expect(saved?.name, 'book.xlsx');
        expect(saved?.bytes, 4);
        expect(seen.method, 'saveBackupFile');
        final args = (seen.arguments as Map).cast<String, Object?>();
        expect(args['suggestedName'], 'book.xlsx');
        expect(args['mime'], xlsxMime);
        expect(args['maxBytes'], NativePlatform.maxBackupFileBytes);
        expect(args['bytes'], <int>[0x50, 0x4b, 0x03, 0x04]);
        expect(args.containsKey('path'), isFalse);
      },
    );

    test(
      'default save reuses the native channel and present stays unsupported',
      () async {
        var calls = 0;
        final arguments = <Map<String, Object?>>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativePlatform.channel, (call) async {
              calls++;
              arguments.add((call.arguments as Map).cast<String, Object?>());
              return calls == 1
                  ? <String, Object?>{'name': 'report.docx', 'bytes': 4}
                  : null;
            });
        final screen = PluginPageScreen(target: _target());
        final save = screen.onSaveDocument;
        expect(screen.onPresentDocument, isNull);
        final payload = PluginDocumentPayload(
          name: 'report.docx',
          mime: docxMime,
          bytes: Uint8List.fromList(const <int>[0x50, 0x4b, 0x03, 0x04]),
          previewTitle: 'Report',
          previewLines: const <String>['Body'],
        );

        expect(await save(payload), isTrue);
        expect(await save(payload), isFalse);
        expect(calls, 2);
        expect(arguments, hasLength(2));
        expect(arguments[0]['suggestedName'], 'report.docx');
        expect(arguments[0]['mime'], docxMime);
        expect(arguments[0].containsKey('path'), isFalse);
      },
    );
  });
}
