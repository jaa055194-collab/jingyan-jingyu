import 'dart:io';

import 'package:jingyu_plugin_runtime/plugin_trust.dart';

import 'file_persistence.dart';

/// `PluginTrustState` 的设备本地文件存储（`<appData>/plugins/trust.json`）。
///
/// 复用 [FilePersistence] 的原子写（`tmp` + `.bak`）与严格解析：
/// - 文件与 `.bak` 都不存在时返回 null，表示“尚未配置信任”，保持既有默认
///   （可选签名策略、空信任集）；
/// - 文件存在但不是合法 v1 快照时抛出 [FormatException]，由上层记录
///   `lastLoadError`，界面显示不可读并在人工修复前禁止写入，绝不静默当空；
/// - 主文件损坏但 `.bak` 可读时按 [FilePersistence] 既有规则从 `.bak` 恢复。
class JsonFilePluginTrustStore implements PluginTrustStore {
  JsonFilePluginTrustStore(File file)
    : _file = file,
      _persistence = FilePersistence(file);

  final File _file;
  final FilePersistence _persistence;

  @override
  Future<PluginTrustState?> load() async {
    final backup = File('${_file.path}.bak');
    if (!await _file.exists() && !await backup.exists()) return null;
    final data = await _persistence.read();
    return PluginTrustState.fromJson(data);
  }

  @override
  Future<void> save(PluginTrustState state) =>
      _persistence.write(state.toJson());
}
