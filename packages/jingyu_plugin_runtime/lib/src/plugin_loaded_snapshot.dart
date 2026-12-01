/// Internal defensive snapshots for loader-produced runtime objects.
///
/// The legacy public loader model predates B4 and contains mutable byte arrays.
/// These helpers copy every mutable boundary so HMR and generated-plugin code
/// can retain trusted state without sharing those arrays with its callers.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_loader.dart';

/// Deep-copy a loaded bundle, including metadata, nested schema JSON and bytes.
///
/// The returned map and entry collections are unmodifiable. Byte arrays are
/// fresh copies; callers that retain a snapshot must not expose them directly.
LoadedPluginBundle snapshotLoadedPluginBundle(LoadedPluginBundle source) {
  final files = <String, Uint8List>{};
  final paths = source.files.keys.toList()..sort();
  for (final path in paths) {
    files[path] = Uint8List.fromList(source.files[path]!);
  }
  return LoadedPluginBundle(
    bundle: _snapshotBundle(source.bundle),
    files: Map<String, Uint8List>.unmodifiable(files),
    sha256Hex: source.sha256Hex,
    entries: List<LoadedPluginEntry>.unmodifiable(
      source.entries.map(_snapshotEntry),
    ),
  );
}

/// JSON-copy and recursively freeze a configuration/schema object.
///
/// Non-JSON values and non-finite numbers fail without echoing source content.
Map<String, Object?> copyPluginJsonObject(Map<String, Object?> source) {
  try {
    final decoded = jsonDecode(jsonEncode(source));
    if (decoded is! Map<Object?, Object?>) {
      throw const FormatException('JSON value must be an object');
    }
    return _freezeJsonMap(decoded);
  } on Object {
    throw const FormatException('configuration must be JSON serializable');
  }
}

PluginBundle _snapshotBundle(PluginBundle source) {
  return PluginBundle.fromJson(<String, Object?>{
    'id': source.id,
    'name': source.name,
    'version': source.version.toString(),
    'apiVersion': source.apiVersion,
    'type': source.type,
    'icon': ?source.icon,
    'locales': <String, Object?>{
      for (final entry in source.locales.entries) entry.key: entry.value,
    },
    'plugins': <Object?>[
      for (final plugin in source.plugins)
        <String, Object?>{
          'runtime': plugin.runtime.name,
          'id': ?plugin.id,
          'entry': ?plugin.entry,
          'slots': List<String>.from(plugin.slots),
          'permissions': plugin.permissions.toList()..sort(),
          'configSchema': ?plugin.configSchema,
          'network': plugin.network,
        },
    ],
    'dependencies': <Object?>[
      for (final dependency in source.dependencies)
        <String, Object?>{'id': dependency.id, 'version': dependency.raw},
    ],
    'platforms': source.platforms.toList()..sort(),
    if (source.integritySha256 != null)
      'integrity': <String, Object?>{'sha256': source.integritySha256},
    if (source.hostVersionConstraintRaw != null)
      'engines': <String, Object?>{'jingyu': source.hostVersionConstraintRaw},
  });
}

LoadedPluginEntry _snapshotEntry(LoadedPluginEntry source) {
  final schema = source.configSchemaJson;
  return LoadedPluginEntry(
    id: source.id,
    runtime: source.runtime,
    entry: source.entry,
    slots: List<String>.unmodifiable(source.slots),
    permissions: Set<String>.unmodifiable(source.permissions),
    configSchema: source.configSchema,
    configSchemaJson: schema == null ? null : copyPluginJsonObject(schema),
    network: source.network,
  );
}

Map<String, Object?> _freezeJsonMap(Map<Object?, Object?> source) {
  final result = <String, Object?>{};
  for (final entry in source.entries) {
    final key = entry.key;
    if (key is! String) {
      throw const FormatException('JSON key must be a string');
    }
    result[key] = _freezeJsonValue(entry.value);
  }
  return Map<String, Object?>.unmodifiable(result);
}

Object? _freezeJsonValue(Object? value) {
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  if (value is Map<Object?, Object?>) return _freezeJsonMap(value);
  if (value is List<Object?>) {
    return List<Object?>.unmodifiable(value.map<Object?>(_freezeJsonValue));
  }
  throw const FormatException('value is not JSON');
}
