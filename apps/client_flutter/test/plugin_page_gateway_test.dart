import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/plugins/plugin_document.dart';
import 'package:client_flutter/features/plugins/plugin_page_gateway.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

PluginGatewayRequest _call(
  String method, [
  Map<String, Object?> params = const {},
]) => PluginGatewayRequest(
  pluginId: 'jingyu.demo.plugin.main',
  bundleId: 'jingyu.demo.plugin',
  method: method,
  scope: PluginBridgeApi.method(method)!.scope,
  params: params,
);

String _docxBase64() {
  final archive = Archive()
    ..addFile(ArchiveFile('[Content_Types].xml', 4, utf8.encode('<xml>')))
    ..addFile(ArchiveFile('_rels/.rels', 4, utf8.encode('<xml>')))
    ..addFile(ArchiveFile('word/document.xml', 4, utf8.encode('<xml>')));
  return base64Encode(ZipEncoder().encode(archive)!);
}

Map<String, Object?> _documentParams({
  String name = 'report.docx',
  String mime =
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
}) => <String, Object?>{
  'name': name,
  'mime': mime,
  'dataBase64': _docxBase64(),
  'previewTitle': 'Quarterly report',
  'previewLines': const <String>['Revenue', 'Costs'],
};

class _CaptureChannel implements PluginSandboxChannel {
  final List<String> sent = <String>[];
  bool closed = false;

  @override
  Future<void> send(String message) async => sent.add(message);

  @override
  Future<void> close() async => closed = true;
}

void main() {
  test('host.getInfo exposes identity without secrets', () async {
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: (_) {},
      onClose: () {},
      onToast: (_) {},
    );
    final info = await gateway.invoke(_call('host.getInfo')) as Map;
    expect(info['bundleId'], 'jingyu.demo.plugin');
    expect(info['pluginId'], 'jingyu.demo.plugin.main');
    expect(info['platform'], 'android');
    expect(info.keys, isNot(contains('token')));
  });

  test('a sandboxed page request reaches the chrome callback', () async {
    final titles = <String>[];
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: titles.add,
      onClose: () {},
      onToast: (_) {},
    );
    final channel = _CaptureChannel();
    final entry = LoadedPluginEntry(
      id: 'jingyu.demo.plugin.main',
      runtime: PluginRuntime.webview,
      entry: 'index.html',
      permissions: const <String>{'host', 'ui.chrome'},
    );
    final session = PluginSandboxSession(
      policy: PluginSandboxPolicy.forEntry(
        bundleId: 'jingyu.demo.plugin',
        entry: entry,
      ),
      channel: channel,
      gateway: gateway,
    );
    await session.start();
    await session.handleRaw(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'ui.setTitle',
        'params': <String, Object?>{'title': 'Android 插件已运行'},
      }),
    );

    expect(titles, <String>['Android 插件已运行']);
    expect(channel.sent.length, 2); // host.ready + success response
    expect(jsonDecode(channel.sent.last)['result'], isNull);
    await session.stop();
  });

  test('UI chrome methods invoke only their own callbacks', () async {
    final titles = <String>[];
    var closed = 0;
    final toasts = <String>[];
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: titles.add,
      onClose: () => closed++,
      onToast: toasts.add,
    );

    await gateway.invoke(_call('ui.setTitle', {'title': '插件页'}));
    await gateway.invoke(_call('ui.close'));
    await gateway.invoke(_call('ui.toast', {'message': '已保存'}));

    expect(titles, ['插件页']);
    expect(closed, 1);
    expect(toasts, ['已保存']);
  });

  test('storage methods are plugin-private and notify persistence', () async {
    final writes = <Map<String, String>>[];
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: (_) {},
      onClose: () {},
      onToast: (_) {},
      onStorageChanged: (values) => writes.add(Map.of(values)),
    );

    expect(
      await gateway.invoke(
        _call('storage.set', {'key': 'theme', 'value': 'dark'}),
      ),
      isTrue,
    );
    expect(
      await gateway.invoke(_call('storage.get', {'key': 'theme'})),
      'dark',
    );
    expect(await gateway.invoke(_call('storage.keys')), contains('theme'));
    expect(
      await gateway.invoke(_call('storage.remove', {'key': 'theme'})),
      isTrue,
    );
    expect(
      await gateway.invoke(_call('storage.get', {'key': 'theme'})),
      isNull,
    );
    expect(writes.last, isEmpty);
  });

  test(
    'slot and config capabilities use owner registry and validated persistence',
    () async {
      final registry = PluginSlotRegistry();
      final entry = LoadedPluginEntry(
        id: 'jingyu.demo.plugin.main',
        runtime: PluginRuntime.webview,
        entry: 'index.html',
        slots: const ['settings.section'],
        permissions: const {'ui.slot', 'config'},
      );
      var saved = <String, Object?>{};
      final gateway = PluginPageGateway(
        bundleId: 'jingyu.demo.plugin',
        pluginId: entry.id,
        platform: 'android',
        onTitle: (_) {},
        onClose: () {},
        onToast: (_) {},
        slots: registry,
        slotEntry: entry,
        readConfig: () => saved,
        writeConfig: (config) async {
          saved = Map<String, Object?>.from(config);
          return true;
        },
      );

      final registered = await gateway.invoke(
        _call('ui.registerSlot', const <String, Object?>{
          'slot': 'settings.section',
          'handle': 'settings-demo',
          'kind': 'webview',
          'entry': 'settings.html',
          'title': '插件设置',
        }),
      ) as Map<String, Object?>;
      expect(registered['handle'], 'settings-demo');
      expect(registry.contributionsFor('settings.section'), hasLength(1));

      await gateway.invoke(
        _call('settings.write', const <String, Object?>{
          'config': <String, Object?>{'mode': 'quiet'},
        }),
      );
      expect(saved, <String, Object?>{'mode': 'quiet'});
      expect(await gateway.invoke(_call('settings.read')), saved);

      expect(
        await gateway.invoke(
          _call('ui.unregisterSlot', const {'handle': 'settings-demo'}),
        ),
        isTrue,
      );
      expect(registry.contributionsFor('settings.section'), isEmpty);
    },
  );

  test(
    'dynamic host cards register and unregister through the real gateway',
    () async {
      final registry = PluginSlotRegistry();
      final entry = LoadedPluginEntry(
        id: 'jingyu.demo.plugin.main',
        runtime: PluginRuntime.webview,
        entry: 'index.html',
        slots: const ['conversation.message.card.vendor.custom'],
        permissions: const {'ui.slot'},
      );
      final gateway = PluginPageGateway(
        bundleId: 'jingyu.demo.plugin',
        pluginId: entry.id,
        platform: 'android',
        onTitle: (_) {},
        onClose: () {},
        onToast: (_) {},
        slots: registry,
        slotEntry: entry,
      );

      final registered = await gateway.invoke(
        _call('ui.registerSlot', const <String, Object?>{
          'slot': 'conversation.message.card.vendor.custom',
          'handle': 'custom-card',
          'kind': 'host',
          'props': <String, Object?>{'label': 'Custom card'},
        }),
      ) as Map<String, Object?>;
      expect(registered['slot'], 'conversation.message.card.vendor.custom');
      expect(
        registry.contributionsFor('conversation.message.card.vendor.custom'),
        hasLength(1),
      );
      expect(
        await gateway.invoke(
          _call('ui.unregisterSlot', const {'handle': 'custom-card'}),
        ),
        isTrue,
      );
      expect(
        registry.contributionsFor('conversation.message.card.vendor.custom'),
        isEmpty,
      );
    },
  );

  test(
    'slot registration cannot exceed persisted granted permissions',
    () async {
      final registry = PluginSlotRegistry();
      final entry = LoadedPluginEntry(
        id: 'jingyu.demo.plugin.main',
        runtime: PluginRuntime.webview,
        entry: 'index.html',
        slots: const ['settings.section'],
        permissions: const {'ui.slot'},
      );
      final gateway = PluginPageGateway(
        bundleId: 'jingyu.demo.plugin',
        pluginId: entry.id,
        platform: 'android',
        onTitle: (_) {},
        onClose: () {},
        onToast: (_) {},
        slots: registry,
        slotEntry: entry,
        policy: PluginSandboxPolicy.forEntry(
          bundleId: 'jingyu.demo.plugin',
          entry: entry,
          grantedPermissions: const {'storage'},
        ),
      );

      await expectLater(
        gateway.invoke(
          _call('ui.registerSlot', const <String, Object?>{
            'slot': 'settings.section',
            'handle': 'forbidden-slot',
            'kind': 'host',
            'props': <String, Object?>{'label': '不得注册'},
          }),
        ),
        throwsA(isA<StateError>()),
      );
      expect(registry.contributionsFor('settings.section'), isEmpty);
    },
  );

  test(
    'document methods decode payloads and invoke only their callbacks',
    () async {
      final saved = <PluginDocumentPayload>[];
      final presented = <PluginDocumentPayload>[];
      final gateway = PluginPageGateway(
        bundleId: 'jingyu.demo.plugin',
        pluginId: 'jingyu.demo.plugin.main',
        platform: 'android',
        onTitle: (_) {},
        onClose: () {},
        onToast: (_) {},
        saveDocument: (document) async {
          saved.add(document);
          return true;
        },
        presentDocument: (document) async {
          presented.add(document);
          return false;
        },
      );

      final params = _documentParams();
      final payloadBytes = base64Decode(params['dataBase64']! as String);
      expect(
        await gateway.invoke(_call('document.save', params)),
        isTrue,
      );
      expect(saved, hasLength(1));
      expect(presented, isEmpty);
      expect(saved.single.name, 'report.docx');
      expect(saved.single.mime, params['mime']);
      expect(saved.single.bytes, payloadBytes);
      expect(saved.single.previewTitle, 'Quarterly report');
      expect(saved.single.previewLines, <String>['Revenue', 'Costs']);

      expect(
        await gateway.invoke(_call('document.present', _documentParams())),
        isFalse,
      );
      expect(saved, hasLength(1));
      expect(presented, hasLength(1));
    },
  );

  test(
    'document methods fail explicitly when callbacks are not installed',
    () async {
      final gateway = PluginPageGateway(
        bundleId: 'jingyu.demo.plugin',
        pluginId: 'jingyu.demo.plugin.main',
        platform: 'android',
        onTitle: (_) {},
        onClose: () {},
        onToast: (_) {},
      );

      await expectLater(
        gateway.invoke(_call('document.save', _documentParams())),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        gateway.invoke(_call('document.present', _documentParams())),
        throwsA(isA<UnsupportedError>()),
      );
    },
  );

  test('invalid document params never reach the save callback', () async {
    var calls = 0;
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: (_) {},
      onClose: () {},
      onToast: (_) {},
      saveDocument: (document) async {
        calls++;
        return true;
      },
    );

    await expectLater(
      gateway.invoke(
        _call('document.save', _documentParams(name: '../report.docx')),
      ),
      throwsArgumentError,
    );
    expect(calls, 0);
  });

  test('unsupported host capabilities fail explicitly', () async {
    final gateway = PluginPageGateway(
      bundleId: 'jingyu.demo.plugin',
      pluginId: 'jingyu.demo.plugin.main',
      platform: 'android',
      onTitle: (_) {},
      onClose: () {},
      onToast: (_) {},
    );
    await expectLater(
      gateway.invoke(
        _call('chat.sendText', {'conversationId': 'c', 'text': 'x'}),
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });
}
