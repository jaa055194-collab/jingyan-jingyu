import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/features/plugins/plugin_runtime_staging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

LoadedPluginBundle _loaded({
  String sha256Hex = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  Map<String, List<int>> files = const <String, List<int>>{
    'plugin.json': <int>[123, 125],
    'web/index.html': <int>[60, 104, 116, 109, 108, 62],
    'assets/readme.txt': <int>[104, 105],
  },
}) {
  final entry = LoadedPluginEntry(
    id: 'jingyu.demo.plugin.main',
    runtime: PluginRuntime.webview,
    entry: 'web/index.html',
    permissions: const <String>{'host'},
  );
  return LoadedPluginBundle(
    bundle: PluginBundle.fromJson(<String, Object?>{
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
          'entry': 'web/index.html',
          'permissions': const <String>['host'],
        },
      ],
    }),
    files: <String, Uint8List>{
      for (final entry in files.entries)
        entry.key: Uint8List.fromList(entry.value),
    },
    sha256Hex: sha256Hex,
    entries: <LoadedPluginEntry>[entry],
  );
}

void main() {
  late Directory temp;
  late PluginRuntimeStager stager;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('plugin_stage_test_');
    stager = PluginRuntimeStager(temp);
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('stages every package file below the sha-named root', () async {
    final bundle = _loaded();
    final root = await stager.stage(bundle);

    expect(root.path, endsWith(bundle.sha256Hex));
    expect(
      File('${root.path}${Platform.pathSeparator}web${Platform.pathSeparator}index.html')
          .readAsStringSync(),
      '<html>',
    );
    expect(
      File('${root.path}${Platform.pathSeparator}plugin.json')
          .readAsBytesSync(),
      <int>[123, 125],
    );
  });

  test('reuses an already staged package', () async {
    final bundle = _loaded();
    final first = await stager.stage(bundle);
    final second = await stager.stage(bundle);
    expect(second.path, first.path);
  });

  test('rejects a file path that leaves the staging root', () async {
    final bundle = _loaded(
      files: <String, List<int>>{
        'plugin.json': <int>[123, 125],
        'web/index.html': <int>[60],
        '../escape.txt': <int>[120],
      },
    );

    await expectLater(
      stager.stage(bundle),
      throwsA(isA<ArgumentError>()),
    );
    final shaRoot = Directory(
      '${temp.path}${Platform.pathSeparator}${bundle.sha256Hex}',
    );
    expect(shaRoot.existsSync(), isFalse);
  });

  test('rejects an invalid package hash before touching the filesystem', () async {
    final bundle = _loaded(sha256Hex: 'not-a-hash');
    await expectLater(
      stager.stage(bundle),
      throwsA(isA<ArgumentError>()),
    );
    expect(temp.listSync(), isEmpty);
  });
}