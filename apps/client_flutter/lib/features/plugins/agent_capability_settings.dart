import 'dart:io';

import '../../data/file_persistence.dart';
import '../../data/plugin_state_store.dart';

/// Device-local persistence for the default-off Agent capability switch.
abstract interface class AgentCapabilityStore {
  /// Null means no preference has been saved; malformed snapshots throw.
  Future<bool?> load();

  Future<void> save(bool enabled);
}

/// Strict JSON persistence next to the installed-plugin state.
final class JsonFileAgentCapabilityStore implements AgentCapabilityStore {
  JsonFileAgentCapabilityStore(File file)
    : _file = file,
      _persistence = FilePersistence(file);

  final File _file;
  final FilePersistence _persistence;

  @override
  Future<bool?> load() async {
    final backup = File('${_file.path}.bak');
    if (!await _file.exists() && !await backup.exists()) return null;
    final data = await _persistence.read();
    if (data.length != 2 ||
        data['version'] != 1 ||
        data['agentEnabled'] is! bool) {
      throw const FormatException('Invalid Agent capability snapshot');
    }
    return data['agentEnabled']! as bool;
  }

  @override
  Future<void> save(bool enabled) => _persistence.write(<String, Object?>{
    'version': 1,
    'agentEnabled': enabled,
  });
}

/// Production composition already owns `<appData>/plugins/packages`. Deriving
/// the sibling `agent.json` here keeps the setting persistent without widening
/// the shell runtime's responsibilities. Memory stores in tests stay session-only.
AgentCapabilityStore? defaultAgentCapabilityStore(
  PluginPackageStore? packages,
) {
  if (packages is! PluginPackageFileStore) return null;
  final pluginsDirectory = packages.directory.parent;
  return JsonFileAgentCapabilityStore(
    File('${pluginsDirectory.path}${Platform.pathSeparator}agent.json'),
  );
}
