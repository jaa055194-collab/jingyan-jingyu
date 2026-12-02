/// Bounded host slot registry for B2 plugin UI contributions.
///
/// Plugins register metadata, never Flutter widgets or executable Dart objects.
/// The client shell owns the actual anchors and renders either a constrained
/// WebView or one of its own schema-driven host components. Registration handles
/// are scoped to their plugin owner and are removed when that owner session ends.
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'plugin_loader.dart';
import 'plugin_sandbox.dart';

/// UI containment risk. Replace is catalogued but never granted by B2.
enum PluginSlotRisk { embed, overlay, replace }

/// Host-owned description of one slot anchor and its limits.
class PluginSlotDescriptor {
  const PluginSlotDescriptor({
    required this.key,
    required this.anchor,
    required this.risk,
    required this.maxContributions,
    required this.allowedKinds,
    this.allowReplace = false,
  });

  final String key;

  /// Stable host anchor identifier used by the Flutter renderer.
  final String anchor;
  final PluginSlotRisk risk;
  final int maxContributions;
  final Set<String> allowedKinds;

  /// Whether this slot can replace host UI. B2 always keeps this false.
  final bool allowReplace;
}

/// One plugin-owned registration. It contains data only, not a Widget.
class PluginSlotRegistration {
  PluginSlotRegistration._({
    required this.pluginId,
    required this.bundleId,
    required this.slot,
    required this.handle,
    required this.kind,
    required this.entryUrl,
    required this.title,
    required this.props,
    required this.order,
    required this.descriptor,
    required this.sequence,
  });

  final String pluginId;
  final String bundleId;
  final String slot;
  final String handle;
  final String kind;
  final String? entryUrl;
  final String? title;
  final Map<String, Object?> props;
  final int order;
  final PluginSlotDescriptor descriptor;
  final int sequence;
  bool _active = true;

  bool get active => _active;
  PluginSlotRisk get risk => descriptor.risk;
  String get anchor => descriptor.anchor;

  Map<String, Object?> toJson() => <String, Object?>{
    'pluginId': pluginId,
    'bundleId': bundleId,
    'slot': slot,
    'handle': handle,
    'kind': kind,
    'entry': entryUrl,
    'title': title,
    'props': props,
    'order': order,
  };
}

/// Registry shared by the sandbox gateway and host UI.
class PluginSlotRegistry {
  PluginSlotRegistry({this.onChanged});

  void Function()? onChanged;
  final Map<String, PluginSlotRegistration> _registrations =
      <String, PluginSlotRegistration>{};
  final Set<String> _sessions = <String>{};
  int _sequence = 0;
  bool _disposed = false;

  static const String webviewKind = 'webview';
  static const String hostKind = 'host';
  static const String messageCardSlotPrefix = 'conversation.message.card.';
  static final RegExp _messageCardTypePattern = RegExp(
    r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}$',
  );

  static const List<PluginSlotDescriptor> catalog = <PluginSlotDescriptor>[
    PluginSlotDescriptor(
      key: 'conversation.composer.actions',
      anchor: 'chat.composer.actions',
      risk: PluginSlotRisk.embed,
      maxContributions: 6,
      allowedKinds: <String>{webviewKind, hostKind},
    ),
    PluginSlotDescriptor(
      key: 'conversation.composer.dock',
      anchor: 'chat.composer.dock',
      risk: PluginSlotRisk.embed,
      maxContributions: 3,
      allowedKinds: <String>{webviewKind},
    ),
    PluginSlotDescriptor(
      key: 'settings.section',
      anchor: 'settings.plugin.sections',
      risk: PluginSlotRisk.embed,
      maxContributions: 12,
      allowedKinds: <String>{webviewKind, hostKind},
    ),
    PluginSlotDescriptor(
      key: 'shell.sidebar.entry',
      anchor: 'shell.navigation.plugins',
      risk: PluginSlotRisk.embed,
      maxContributions: 8,
      allowedKinds: <String>{webviewKind, hostKind},
    ),
    PluginSlotDescriptor(
      key: 'shell.overlay',
      anchor: 'shell.plugin.overlay',
      risk: PluginSlotRisk.overlay,
      maxContributions: 1,
      allowedKinds: <String>{webviewKind},
    ),
    PluginSlotDescriptor(
      key: 'page.plugin',
      anchor: 'plugin.page.host',
      risk: PluginSlotRisk.embed,
      maxContributions: 16,
      allowedKinds: <String>{webviewKind},
    ),
  ];

  static const List<String> supportedSlotKeys = <String>[
    'conversation.composer.actions',
    'conversation.composer.dock',
    'settings.section',
    'shell.sidebar.entry',
    'shell.overlay',
    'page.plugin',
  ];

  static PluginSlotDescriptor? descriptorFor(String slot) {
    for (final descriptor in catalog) {
      if (descriptor.key == slot) return descriptor;
    }
    final cardType = messageCardType(slot);
    if (cardType != null) {
      return PluginSlotDescriptor(
        key: slot,
        anchor: 'chat.message.card',
        risk: PluginSlotRisk.embed,
        maxContributions: 1,
        allowedKinds: <String>{hostKind},
      );
    }
    return null;
  }

  /// The custom card type in a dynamic slot, or null for another/invalid slot.
  static String? messageCardType(String slot) {
    if (!slot.startsWith(messageCardSlotPrefix)) return null;
    final type = slot.substring(messageCardSlotPrefix.length);
    return _messageCardTypePattern.hasMatch(type) ? type : null;
  }

  static bool isSupportedSlot(String slot) => descriptorFor(slot) != null;

  List<PluginSlotRegistration> get registrations {
    final list = _registrations.values.where((item) => item.active).toList();
    list.sort((a, b) {
      final bySlot = a.slot.compareTo(b.slot);
      if (bySlot != 0) return bySlot;
      final byOrder = a.order.compareTo(b.order);
      return byOrder != 0 ? byOrder : a.sequence.compareTo(b.sequence);
    });
    return List<PluginSlotRegistration>.unmodifiable(list);
  }

  List<PluginSlotRegistration> contributionsFor(String slot) =>
      List<PluginSlotRegistration>.unmodifiable(
        registrations.where((item) => item.slot == slot),
      );

  PluginSlotRegistration register({
    required String pluginId,
    required String bundleId,
    required Map<String, Object?> params,
    required PluginSandboxPolicy policy,
    required LoadedPluginEntry entry,
  }) {
    if (_disposed) throw StateError('slot 注册表已关闭');
    if (pluginId.isEmpty || bundleId.isEmpty) {
      throw ArgumentError('pluginId/bundleId 不能为空');
    }
    if (policy.pluginId != pluginId || policy.bundleId != bundleId) {
      throw StateError('slot owner 与沙箱会话不一致');
    }
    if (!policy.permissions.contains('ui.slot') ||
        !policy.allowedMethods.contains('ui.registerSlot') ||
        !entry.permissions.contains('ui.slot')) {
      throw StateError('未授予 ui.slot 权限');
    }
    final slot = _requiredString(params, 'slot', 128);
    final descriptor = descriptorFor(slot);
    if (descriptor == null) {
      throw ArgumentError.value(slot, 'slot', '当前版本不渲染此 slot');
    }
    if (!entry.slots.contains(slot)) {
      throw StateError('插件清单未声明 slot：$slot');
    }
    final handle = _requiredString(params, 'handle', 64);
    if (!_handlePattern.hasMatch(handle)) {
      throw ArgumentError.value(handle, 'handle', '句柄格式不合法');
    }
    final key = _key(pluginId, handle);
    if (_registrations.containsKey(key)) {
      throw StateError('同一 owner 的 slot handle 已存在');
    }
    if (contributionsFor(slot).length >= descriptor.maxContributions) {
      throw StateError('slot $slot 已达到贡献上限');
    }
    _checkAllowed(params, const <String>{
      'slot',
      'handle',
      'kind',
      'entry',
      'title',
      'props',
      'order',
      'replace',
    });
    final kind = params['kind'] ?? webviewKind;
    if (kind is! String || !descriptor.allowedKinds.contains(kind)) {
      throw ArgumentError.value(kind, 'kind', '该 slot 不支持此内容类型');
    }
    if (params['replace'] == true || descriptor.allowReplace) {
      throw ArgumentError('B2 不允许替换宿主 UI');
    }
    final title = params['title'];
    if (title != null &&
        (title is! String || title.isEmpty || title.length > 80)) {
      throw ArgumentError.value(title, 'title', '标题必须是 1–80 字符字符串');
    }
    final order = params['order'] ?? 0;
    if (order is! int || order < -1000 || order > 1000) {
      throw ArgumentError.value(order, 'order', 'order 必须是 -1000…1000 的整数');
    }
    final rawProps = params['props'] ?? const <String, Object?>{};
    if (rawProps is! Map) {
      throw ArgumentError.value(rawProps, 'props', '必须是 JSON 对象');
    }
    final props = _freezeObject(rawProps);
    if (utf8.encode(jsonEncode(props)).length > 16 * 1024) {
      throw ArgumentError.value(rawProps, 'props', 'props 超过 16 KiB');
    }
    final rawEntry = params['entry'];
    String? entryUrl;
    if (kind == webviewKind) {
      if (entry.runtime != PluginRuntime.webview) {
        throw StateError('WebView slot 只能来自 webview 插件行');
      }
      if (rawEntry is! String ||
          sanitizePackageEntryPath(rawEntry) != rawEntry) {
        throw ArgumentError.value(rawEntry, 'entry', '必须是安全的包内相对路径');
      }
      entryUrl = rawEntry;
    } else {
      if (rawEntry != null) {
        throw ArgumentError('host 组件不能携带可执行 entry');
      }
      _requireStringProp(props, 'label', 80);
      final action = props['action'];
      if (messageCardType(slot) != null && action != null) {
        throw ArgumentError('消息卡片不开放动作或导航');
      }
      if (action != null &&
          (action is! String || !_actionPattern.hasMatch(action))) {
        throw ArgumentError.value(action, 'props.action', '动作名格式不合法');
      }
    }
    _sessions.add(pluginId);
    final registration = PluginSlotRegistration._(
      pluginId: pluginId,
      bundleId: bundleId,
      slot: slot,
      handle: handle,
      kind: kind,
      entryUrl: entryUrl,
      title: title as String?,
      props: props,
      order: order,
      descriptor: descriptor,
      sequence: _sequence++,
    );
    _registrations[key] = registration;
    onChanged?.call();
    return registration;
  }

  bool unregister({required String pluginId, required String handle}) {
    final key = _key(pluginId, handle);
    final registration = _registrations[key];
    if (registration == null) return false;
    registration._active = false;
    _registrations.remove(key);
    onChanged?.call();
    return true;
  }

  /// Remove every registration owned by a sandbox session. Idempotent.
  Future<void> endSession(String pluginId) async {
    _sessions.remove(pluginId);
    var changed = false;
    for (final entry in _registrations.entries.toList()) {
      if (entry.value.pluginId == pluginId) {
        entry.value._active = false;
        _registrations.remove(entry.key);
        changed = true;
      }
    }
    if (changed) onChanged?.call();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final registration in _registrations.values) {
      registration._active = false;
    }
    _registrations.clear();
    _sessions.clear();
    onChanged?.call();
  }

  static final RegExp _handlePattern = RegExp(r'^[a-z][a-z0-9_-]{0,63}$');
  static final RegExp _actionPattern = RegExp(
    r'^[a-z][a-z0-9]*(\.[a-z][a-z0-9_-]*)+$',
  );

  static String _key(String pluginId, String handle) =>
      '${pluginId.toLowerCase()}\u0000$handle';

  static String _requiredString(
    Map<String, Object?> params,
    String key,
    int maxLength,
  ) {
    final value = params[key];
    if (value is! String || value.isEmpty || value.length > maxLength) {
      throw ArgumentError.value(value, key, '必须是 1–$maxLength 字符字符串');
    }
    return value;
  }

  static void _requireStringProp(
    Map<String, Object?> props,
    String key,
    int maxLength,
  ) {
    final value = props[key];
    if (value is! String || value.isEmpty || value.length > maxLength) {
      throw ArgumentError.value(value, 'props.$key', '必须是非空短字符串');
    }
  }

  static void _checkAllowed(Map<String, Object?> params, Set<String> allowed) {
    for (final key in params.keys) {
      if (!allowed.contains(key)) {
        throw ArgumentError.value(key, 'params', '未知 registerSlot 参数');
      }
    }
  }

  static Map<String, Object?> _freezeObject(Map<Object?, Object?> value) =>
      _freeze(value, 0) as Map<String, Object?>;

  static Object? _freeze(Object? value, int depth) {
    if (depth > 8) throw ArgumentError('props 嵌套超过上限');
    if (value == null || value is String || value is bool) return value;
    if (value is num) {
      if (!value.isFinite) throw ArgumentError('props 不接受非有限数字');
      return value;
    }
    if (value is Map) {
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        if (entry.key is! String) {
          throw ArgumentError('props 对象键必须是字符串');
        }
        result[entry.key as String] = _freeze(entry.value, depth + 1);
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    if (value is List) {
      return List<Object?>.unmodifiable(
        value.map((item) => _freeze(item, depth + 1)),
      );
    }
    throw ArgumentError('props 含非 JSON 值');
  }
}
