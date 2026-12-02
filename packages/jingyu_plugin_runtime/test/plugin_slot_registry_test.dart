import 'package:jingyu_client_kit/jingyu_client_kit.dart' show PluginRuntime;
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

LoadedPluginEntry _entry({
  required String id,
  List<String> slots = const <String>[],
  Set<String> permissions = const <String>{'ui.slot'},
  String network = 'deny',
}) => LoadedPluginEntry(
  id: id,
  runtime: PluginRuntime.webview,
  entry: 'index.html',
  slots: slots,
  permissions: permissions,
  network: network,
);

Map<String, Object?> _validParams({String slot = 'shell.sidebar.entry'}) =>
    <String, Object?>{
      'slot': slot,
      'handle': 'dock-1',
      'kind': 'webview',
      'entry': 'slot.html',
      'title': '插件条目',
      'props': <String, Object?>{'label': '打开插件'},
      'order': 5,
    };

void main() {
  group('PluginSlotDescriptor', () {
    test('每個 B2 插槽都有宿主锚点、上限与风险描述', () {
      for (final key in PluginSlotRegistry.supportedSlotKeys) {
        final descriptor = PluginSlotRegistry.descriptorFor(key);
        expect(descriptor, isNotNull, reason: key);
        expect(descriptor!.anchor, isNotEmpty);
        expect(descriptor.maxContributions, greaterThan(0));
      }
      expect(
        PluginSlotRegistry.descriptorFor('conversation.row.decoration'),
        isNull,
      );
      final card = PluginSlotRegistry.descriptorFor(
        'conversation.message.card.demo',
      );
      expect(card, isNotNull);
      expect(card!.anchor, 'chat.message.card');
      expect(card.maxContributions, 1);
      expect(
        PluginSlotRegistry.descriptorFor('conversation.message.card.'),
        isNull,
      );
      expect(
        PluginSlotRegistry.descriptorFor('conversation.message.card../bad'),
        isNull,
      );
    });
  });

  group('PluginSlotRegistry.register', () {
    test('登记并返回可冻结的贡献快照', () {
      final registry = PluginSlotRegistry();
      final registration = registry.register(
        pluginId: 'plugin.a',
        bundleId: 'bundle.a',
        params: _validParams(),
        policy: PluginSandboxPolicy.forEntry(
          bundleId: 'bundle.a',
          entry: _entry(id: 'plugin.a', slots: const ['shell.sidebar.entry']),
        ),
        entry: _entry(id: 'plugin.a', slots: const ['shell.sidebar.entry']),
      );

      expect(registration.slot, 'shell.sidebar.entry');
      expect(registration.risk, PluginSlotRisk.embed);
      expect(registration.entryUrl, 'slot.html');
      expect(registry.contributionsFor('shell.sidebar.entry'), [registration]);
      expect(
        () => registration.props['label'] = 'changed',
        throwsUnsupportedError,
      );
    });

    test('动态消息卡片只允许 host 模板并随 owner 会话清理', () async {
      final registry = PluginSlotRegistry();
      const slot = 'conversation.message.card.vendor.custom';
      final entry = _entry(id: 'plugin.a', slots: const [slot]);
      final policy = PluginSandboxPolicy.forEntry(
        bundleId: 'bundle.a',
        entry: entry,
      );
      final params = _validParams(slot: slot)
        ..['kind'] = 'host'
        ..remove('entry')
        ..['props'] = <String, Object?>{'label': 'Custom card'};
      final registration = registry.register(
        pluginId: entry.id,
        bundleId: 'bundle.a',
        params: params,
        policy: policy,
        entry: entry,
      );
      expect(registration.slot, slot);
      expect(registration.kind, PluginSlotRegistry.hostKind);
      expect(registration.entryUrl, isNull);
      await registry.endSession(entry.id);
      expect(registry.contributionsFor(slot), isEmpty);
      expect(
        () => registry.register(
          pluginId: entry.id,
          bundleId: 'bundle.a',
          params: _validParams(slot: slot),
          policy: policy,
          entry: entry,
        ),
        throwsArgumentError,
      );
      expect(
        () => registry.register(
          pluginId: entry.id,
          bundleId: 'bundle.a',
          params: Map<String, Object?>.of(params)
            ..['handle'] = 'with-action'
            ..['props'] = <String, Object?>{
              'label': 'Custom card',
              'action': 'open.external',
            },
          policy: policy,
          entry: entry,
        ),
        throwsArgumentError,
      );
      expect(registry.contributionsFor(slot), isEmpty);
    });

    test('entry 非安全包路径或不在声明 slots 时拒绝', () {
      final registry = PluginSlotRegistry();
      final entry = _entry(id: 'plugin.a', slots: const ['settings.section']);
      final policy = PluginSandboxPolicy.forEntry(
        bundleId: 'bundle.a',
        entry: entry,
      );
      expect(
        () => registry.register(
          pluginId: 'plugin.a',
          bundleId: 'bundle.a',
          params: _validParams(slot: 'settings.section')
            ..['entry'] = '../x.html',
          policy: policy,
          entry: entry,
        ),
        throwsArgumentError,
      );
      expect(
        () => registry.register(
          pluginId: 'plugin.a',
          bundleId: 'bundle.a',
          params: _validParams(slot: 'shell.overlay'),
          policy: policy,
          entry: entry,
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('宿主渲染 slot 不允许参数内携带代码', () {
      final registry = PluginSlotRegistry();
      final entry = _entry(
        id: 'plugin.a',
        slots: const ['conversation.composer.actions'],
      );
      expect(
        () => registry.register(
          pluginId: 'plugin.a',
          bundleId: 'bundle.a',
          params: _validParams(slot: 'conversation.composer.actions')
            ..['kind'] = 'host'
            ..['entry'] = 'evil.js',
          policy: PluginSandboxPolicy.forEntry(
            bundleId: 'bundle.a',
            entry: entry,
          ),
          entry: entry,
        ),
        throwsArgumentError,
      );
    });

    test('owner 生命周期：会话结束与重复 handle 都被拒绝', () async {
      final registry = PluginSlotRegistry();
      final entry = _entry(id: 'plugin.a', slots: const ['shell.overlay']);
      final registration = registry.register(
        pluginId: 'plugin.a',
        bundleId: 'bundle.a',
        params: _validParams(slot: 'shell.overlay')..['kind'] = 'webview',
        policy: PluginSandboxPolicy.forEntry(
          bundleId: 'bundle.a',
          entry: entry,
        ),
        entry: entry,
      );
      expect(registration.active, isTrue);
      expect(
        () => registry.register(
          pluginId: 'plugin.a',
          bundleId: 'bundle.a',
          params: _validParams(slot: 'shell.overlay'),
          policy: PluginSandboxPolicy.forEntry(
            bundleId: 'bundle.a',
            entry: entry,
          ),
          entry: entry,
        ),
        throwsA(isA<StateError>()),
      );
      await registry.endSession('plugin.a');
      expect(registration.active, isFalse);
      expect(registry.contributionsFor('shell.overlay'), isEmpty);
    });

    test('同一插槽达到上限后拒绝新增', () {
      final registry = PluginSlotRegistry();
      final entry = _entry(
        id: 'plugin.a',
        slots: const ['conversation.composer.actions'],
      );
      for (var index = 0; index < 6; index++) {
        registry.register(
          pluginId: 'plugin.$index',
          bundleId: 'bundle.$index',
          params: _validParams(slot: 'conversation.composer.actions')
            ..['handle'] = 'h$index'
            ..['kind'] = 'host'
            ..remove('entry')
            ..['props'] = <String, Object?>{'label': 'A$index'},
          policy: PluginSandboxPolicy.forEntry(
            bundleId: 'bundle.$index',
            entry: entry.copyWith(id: 'plugin.$index'),
          ),
          entry: entry.copyWith(id: 'plugin.$index'),
        );
      }
      expect(
        () => registry.register(
          pluginId: 'plugin.overflow',
          bundleId: 'bundle.overflow',
          params: _validParams(slot: 'conversation.composer.actions')
            ..['handle'] = 'overflow'
            ..['kind'] = 'host'
            ..remove('entry'),
          policy: PluginSandboxPolicy.forEntry(
            bundleId: 'bundle.overflow',
            entry: entry.copyWith(id: 'plugin.overflow'),
          ),
          entry: entry.copyWith(id: 'plugin.overflow'),
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}

extension on LoadedPluginEntry {
  LoadedPluginEntry copyWith({String? id}) => LoadedPluginEntry(
    id: id ?? this.id,
    runtime: runtime,
    entry: entry,
    slots: slots,
    permissions: permissions,
    network: network,
  );
}
