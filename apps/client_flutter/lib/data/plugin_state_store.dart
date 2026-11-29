import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'file_persistence.dart';

/// `PluginManagerState` 的设备本地文件存储。
///
/// 复用 [FilePersistence] 的原子写（`tmp` + `.bak`）与严格解析：
/// - 文件不存在（含 `.bak`）时返回 null，表示首次运行；
/// - 文件存在但不是合法 [PluginManagerState] 时抛出 [FormatException]，
///   由 [PluginManager.restore] 记录 `lastLoadError`，绝不静默当作空状态。
class JsonFilePluginManagerStore implements PluginManagerStore {
  JsonFilePluginManagerStore(File file)
    : _file = file,
      _persistence = FilePersistence(file);

  final File _file;
  final FilePersistence _persistence;

  @override
  Future<PluginManagerState?> load() async {
    final backup = File('${_file.path}.bak');
    if (!await _file.exists() && !await backup.exists()) return null;
    final data = await _persistence.read();
    return PluginManagerState.fromJson(data);
  }

  @override
  Future<void> save(PluginManagerState state) =>
      _persistence.write(state.toJson());
}

/// 已安装插件包字节存储接口（便于测试注入内存实现）。
abstract interface class PluginPackageStore {
  Future<void> writePackage(String sha256Hex, Uint8List bytes);
  Future<Uint8List?> readPackage(String sha256Hex);
  Future<bool> hasPackage(String sha256Hex);
  Future<void> deletePackage(String sha256Hex);
}

/// 已安装插件包字节的落盘存储（`<appData>/plugins/packages/<sha256>.jingyu-plugin`）。
///
/// 目的：管理器快照只保存元数据；真实运行适配器接入后仍需原始包字节。
/// 写入采用临时文件 + rename 的原子替换，读取有界（包字节上限 64 MiB，
/// 额外留 1 MiB 余量），删除为 best-effort。
class PluginPackageFileStore implements PluginPackageStore {
  PluginPackageFileStore(this.directory);

  final Directory directory;

  /// 与 `PluginPackageLimits.maxTotalUncompressedBytes` 对应的包字节硬上限；
  /// 再留 1 MiB 余量，避免正常压缩开销被误拒。
  static const int maxPackageBytes = 64 * 1024 * 1024 + 1024 * 1024;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  File fileFor(String sha256Hex) {
    if (!_sha256Pattern.hasMatch(sha256Hex)) {
      throw const FormatException('sha256Hex 必须是 64 位小写十六进制');
    }
    return File(
      '${directory.path}${Platform.pathSeparator}$sha256Hex.jingyu-plugin',
    );
  }

  @override
  Future<bool> hasPackage(String sha256Hex) async {
    final file = fileFor(sha256Hex);
    return file.exists();
  }

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async {
    if (bytes.isEmpty) throw const FormatException('插件包字节为空');
    if (bytes.length > maxPackageBytes) {
      throw FormatException('插件包字节 ${bytes.length} 超过上限 $maxPackageBytes');
    }
    final target = fileFor(sha256Hex);
    await directory.create(recursive: true);
    final temporary = File('${target.path}.tmp');
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      // rename 覆盖目标，不先删除目标文件，避免出现目标文件不存在的窗口。
      await temporary.rename(target.path);
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (_) {
        // 清理失败不掩盖原始写入错误。
      }
      rethrow;
    }
  }

  /// 读取包字节；文件不存在返回 null，超过上限抛出 [FormatException]。
  @override
  Future<Uint8List?> readPackage(String sha256Hex) async {
    final file = fileFor(sha256Hex);
    if (!await file.exists()) return null;
    final length = await file.length();
    if (length > maxPackageBytes) {
      throw FormatException('插件包文件 $length 字节超过上限 $maxPackageBytes');
    }
    return file.readAsBytes();
  }

  /// 删除包文件；文件不存在视为成功。调用方对失败只做提示，不改变管理器结果。
  @override
  Future<void> deletePackage(String sha256Hex) async {
    final file = fileFor(sha256Hex);
    if (await file.exists()) await file.delete();
  }
}
