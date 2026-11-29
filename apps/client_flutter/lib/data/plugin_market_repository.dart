import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'file_persistence.dart';

/// 市场包文件（`<sha256Hex>.jingyu-plugin`）读写接口。
abstract interface class PluginMarketPackageRepository {
  Future<void> writePackage(String sha256Hex, Uint8List bytes);

  /// 文件不存在或不可读时抛异常。
  Future<Uint8List> readPackage(String sha256Hex);

  /// 文件不存在视为成功。
  Future<void> deletePackage(String sha256Hex);
}

/// `<appData>/plugins/market` 目录实现的私有市场仓储：
///
/// ```text
/// market/
///   market.json                        # PrivatePluginMarketState（严格解析）
///   <sha256Hex>.jingyu-plugin          # 市场保存的插件包字节
/// ```
///
/// 状态文件复用 [FilePersistence] 的原子写（tmp + `.bak`）与备份回退；
/// 包文件使用临时文件 + rename 原子替换，读取有界（64 MiB + 1 MiB 余量）。
class DirectoryPluginMarketRepository
    implements PrivatePluginMarketStore, PluginMarketPackageRepository {
  DirectoryPluginMarketRepository(this.directory)
    : _stateFile = File(
        '${directory.path}${Platform.pathSeparator}market.json',
      ),
      _persistence = FilePersistence(
        File('${directory.path}${Platform.pathSeparator}market.json'),
      );

  final Directory directory;
  final File _stateFile;
  final FilePersistence _persistence;

  static const int maxPackageBytes = 64 * 1024 * 1024 + 1024 * 1024;
  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  File _packageFile(String sha256Hex) {
    if (!_sha256Pattern.hasMatch(sha256Hex)) {
      throw const FormatException('sha256Hex 必须是 64 位小写十六进制');
    }
    return File(
      '${directory.path}${Platform.pathSeparator}$sha256Hex.jingyu-plugin',
    );
  }

  @override
  Future<PrivatePluginMarketState?> load() async {
    final backup = File('${_stateFile.path}.bak');
    if (!await _stateFile.exists() && !await backup.exists()) return null;
    final data = await _persistence.read();
    return PrivatePluginMarketState.fromJson(data);
  }

  @override
  Future<void> save(PrivatePluginMarketState state) =>
      _persistence.write(state.toJson());

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async {
    if (bytes.isEmpty) throw const FormatException('插件包字节为空');
    if (bytes.length > maxPackageBytes) {
      throw FormatException('插件包字节 ${bytes.length} 超过上限 $maxPackageBytes');
    }
    final target = _packageFile(sha256Hex);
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

  @override
  Future<Uint8List> readPackage(String sha256Hex) async {
    final file = _packageFile(sha256Hex);
    final length = await file.length();
    if (length > maxPackageBytes) {
      throw FormatException('市场插件包文件 $length 字节超过上限 $maxPackageBytes');
    }
    return file.readAsBytes();
  }

  @override
  Future<void> deletePackage(String sha256Hex) async {
    final file = _packageFile(sha256Hex);
    if (await file.exists()) await file.delete();
  }
}
