import 'package:flutter/foundation.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'plugin_document.dart';

/// Host capabilities available to an Android WebView plugin page.
///
/// The sandbox session has already enforced the declared permission scope and
/// method whitelist; this gateway still accepts only the methods implemented by
/// the page adapter. Anything else fails explicitly instead of pretending the
/// capability exists.
class PluginPageGateway implements PluginSandboxGateway {
  PluginPageGateway({
    required this.bundleId,
    required this.pluginId,
    required this.platform,
    required this.onTitle,
    required this.onClose,
    required this.onToast,
    Map<String, String> initialStorage = const <String, String>{},
    this.onStorageChanged,
    this.slots,
    this.slotEntry,
    this.policy,
    this.readConfig,
    this.writeConfig,
    this.saveDocument,
    this.presentDocument,
  }) : _storage = Map<String, String>.from(initialStorage);

  final String bundleId;
  final String pluginId;
  final String platform;
  final void Function(String title) onTitle;
  final VoidCallback onClose;
  final void Function(String message) onToast;
  final void Function(Map<String, String> values)? onStorageChanged;
  final PluginSlotRegistry? slots;
  final LoadedPluginEntry? slotEntry;
  final PluginSandboxPolicy? policy;
  final Map<String, Object?> Function()? readConfig;
  final Future<Object?> Function(Map<String, Object?> config)? writeConfig;
  final PluginDocumentSave? saveDocument;
  final PluginDocumentPresent? presentDocument;

  final Map<String, String> _storage;

  @override
  Future<Object?> invoke(PluginGatewayRequest request) async {
    switch (request.method) {
      case 'host.getInfo':
        return <String, Object?>{
          'bundleId': bundleId,
          'pluginId': pluginId,
          'platform': platform,
          'apiVersion': pluginBridgeProtocolVersion,
        };
      case 'host.log':
        // Page-authored diagnostic text can contain private content; log only
        // that a log call happened, never its params.
        debugPrint('插件 $pluginId 调用了 host.log');
        return null;
      case 'ui.setTitle':
        onTitle(_requiredString(request.params, 'title'));
        return null;
      case 'ui.close':
        onClose();
        return null;
      case 'ui.toast':
        onToast(_requiredString(request.params, 'message'));
        return null;
      case 'document.save':
        final save = saveDocument;
        if (save == null) {
          throw UnsupportedError('当前页面宿主未接入 document.save');
        }
        return save(PluginDocumentPayload.fromBridgeParams(request.params));
      case 'document.present':
        final present = presentDocument;
        if (present == null) {
          throw UnsupportedError('当前页面宿主未接入 document.present');
        }
        return present(PluginDocumentPayload.fromBridgeParams(request.params));
      case 'storage.get':
        return _storage[_requiredString(request.params, 'key')];
      case 'storage.set':
        final key = _requiredString(request.params, 'key');
        final value = request.params['value'];
        if (value is! String) {
          throw ArgumentError.value(value, 'value', '插件存储值必须是字符串');
        }
        _storage[key] = value;
        onStorageChanged?.call(Map<String, String>.unmodifiable(_storage));
        return true;
      case 'storage.remove':
        final key = _requiredString(request.params, 'key');
        _storage.remove(key);
        onStorageChanged?.call(Map<String, String>.unmodifiable(_storage));
        return true;
      case 'storage.keys':
        return _storage.keys.toList(growable: false);
      case 'ui.registerSlot':
        final registry = slots;
        final entry = slotEntry;
        if (registry == null || entry == null) {
          throw UnsupportedError('当前页面宿主未接入 slot 注册表');
        }
        final registration = registry.register(
          pluginId: pluginId,
          bundleId: bundleId,
          params: request.params,
          policy:
              policy ??
              PluginSandboxPolicy.forEntry(bundleId: bundleId, entry: entry),
          entry: entry,
        );
        return registration.toJson();
      case 'ui.unregisterSlot':
        final registry = slots;
        if (registry == null) {
          throw UnsupportedError('当前页面宿主未接入 slot 注册表');
        }
        return registry.unregister(
          pluginId: pluginId,
          handle: _requiredString(request.params, 'handle'),
        );
      case 'settings.read':
        final reader = readConfig;
        if (reader == null) throw UnsupportedError('当前页面宿主未接入配置存储');
        return reader();
      case 'settings.write':
        final writer = writeConfig;
        if (writer == null) throw UnsupportedError('当前页面宿主未接入配置存储');
        final config = request.params['config'];
        if (config is! Map) {
          throw ArgumentError.value(config, 'config', '必须是 JSON 对象');
        }
        return writer(Map<String, Object?>.from(config));
      default:
        throw UnsupportedError(
          '页面插件暂不支持宿主能力 ${request.method}；当前只开放 host/document/ui/storage/config',
        );
    }
  }

  Map<String, String> get storage => Map<String, String>.unmodifiable(_storage);

  static String _requiredString(Map<String, Object?> params, String key) {
    final value = params[key];
    if (value is String && value.isNotEmpty) return value;
    throw ArgumentError.value(value, key, '必须是非空字符串');
  }
}
