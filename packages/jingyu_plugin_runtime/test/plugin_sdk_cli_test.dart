import 'dart:convert';
import 'dart:io';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

Future<ProcessResult> _run(List<String> args) => Process.run(
  Platform.resolvedExecutable,
  <String>['bin/plugin_sdk.dart', ...args],
  workingDirectory: Directory.current.path,
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

void _writePlugin(
  Directory root, {
  String slots = '["settings.section"]',
  List<String> platforms = const ['android'],
}) {
  root.createSync(recursive: true);
  File('${root.path}/plugin.json').writeAsStringSync(
    jsonEncode(<String, Object?>{
      'id': 'jingyu.sample.cli',
      'name': 'CLI 示例',
      'version': '1.0.0',
      'apiVersion': 1,
      'type': 'bundle',
      'platforms': platforms,
      'plugins': <Object?>[
        <String, Object?>{
          'id': 'jingyu.sample.cli.main',
          'runtime': 'webview',
          'entry': 'index.html',
          'slots': jsonDecode(slots),
          'permissions': const ['ui.slot'],
          'configSchema': 'config.schema.json',
        },
      ],
    }),
  );
  File('${root.path}/index.html').writeAsStringSync('<html></html>');
  File('${root.path}/config.schema.json').writeAsStringSync(
    jsonEncode(<String, Object?>{
      'properties': <String, Object?>{
        'mode': <String, Object?>{'type': 'string', 'default': 'quiet'},
      },
    }),
  );
}

void main() {
  test('check and pack validate a real plugin directory end to end', () async {
    final temp = Directory.systemTemp.createTempSync('plugin_sdk_cli_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory('${temp.path}/plugin');
    _writePlugin(root);

    final check = await _run(['check', root.path]);
    expect(check.exitCode, 0, reason: '${check.stderr}');
    expect(check.stdout, contains('CHECK_OK'));
    expect(check.stdout, contains('sha256='));

    final output = '${temp.path}/sample.jingyu-plugin';
    final pack = await _run(['pack', root.path, output]);
    expect(pack.exitCode, 0, reason: '${pack.stderr}');
    final loaded = loadPluginBundle(
      File(output).readAsBytesSync(),
      platform: 'android',
    );
    expect(loaded.ok, isTrue, reason: '${loaded.issues}');
    expect(loaded.bundle!.entries.single.configSchemaJson, isNotNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('check rejects an explicit Windows client target', () async {
    final temp = Directory.systemTemp.createTempSync('plugin_sdk_cli_windows_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory('${temp.path}/plugin');
    _writePlugin(root, platforms: const ['android', 'windows']);

    final check = await _run(['check', root.path, 'windows']);

    expect(check.exitCode, isNot(0));
    expect(check.stderr, contains('未知平台：windows'));
    expect(check.stdout, isNot(contains('CHECK_OK')));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('check rejects a slot that B2 cannot render', () async {
    final temp = Directory.systemTemp.createTempSync('plugin_sdk_cli_bad_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory('${temp.path}/plugin');
    _writePlugin(root, slots: '["conversation.row.decoration"]');
    final check = await _run(['check', root.path]);
    expect(check.exitCode, isNot(0));
    expect(check.stderr, contains('conversation.row.decoration'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
