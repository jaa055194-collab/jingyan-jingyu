/// R3/E2 第二物理磁盘守卫的卷身份探测（FR-64）。
///
/// 备份根目录必须与数据目录位于**不同存储卷**；同一卷直接拒绝（除非操作者
/// 显式覆盖并在台账记录）。卷身份：
/// * Windows：`GetVolumePathNameW` 解析卷挂载点 + `GetVolumeInformationW`
///   读取卷序列号（挂载卷/不同盘符可区分）；FFI 失败回退盘符根。
/// * POSIX：`stat -c %d`（GNU）或 `stat -f %d`（BSD/macOS）取设备号；都失败
///   回退 `/`（fail-closed：未知一律视为同卷，必须显式覆盖）。
///
/// 真实第二物理磁盘/真实设备属于已批准的未验证边界；测试用两个目录 + 注入
/// 的假探针模拟“不同卷”，并用真实默认探针对同卷目录验证拒绝路径。
library;

import 'dart:ffi';
import 'dart:io';

import 'backup_models.dart';

/// 默认卷身份探测。
class DefaultBackupVolumeProbe implements BackupVolumeProbe {
  const DefaultBackupVolumeProbe();

  @override
  String volumeIdOf(String path) {
    final existing = _existingDirectory(path);
    if (Platform.isWindows) {
      return _windowsVolumeId(existing);
    }
    return _posixVolumeId(existing);
  }

  static String _existingDirectory(String path) {
    var current = Directory(path).absolute.path;
    for (var i = 0; i < 64; i++) {
      if (Directory(current).existsSync()) return current;
      final parent = Directory(current).parent.path;
      if (parent == current) break;
      current = parent;
    }
    return Directory.current.absolute.path;
  }

  static String _windowsVolumeId(String directory) {
    try {
      final id = _windowsVolumeSerial(directory);
      if (id != null) return 'win:$id';
    } catch (_) {
      // 落到盘符根回退。
    }
    final root = _windowsRoot(directory);
    return 'win-root:${root.toLowerCase()}';
  }

  static String _windowsRoot(String directory) {
    final normalized = directory.replaceAll('/', '\\');
    if (normalized.startsWith(r'\\')) {
      final parts = normalized.split('\\').where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) return '\\\\${parts[0]}\\${parts[1]}';
    }
    if (normalized.length >= 2 && normalized[1] == ':') {
      return '${normalized.substring(0, 2)}\\';
    }
    return normalized;
  }

  static String? _windowsVolumeSerial(String directory) {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final localAlloc = kernel32
        .lookupFunction<
          Pointer<Void> Function(Uint32, IntPtr),
          Pointer<Void> Function(int, int)
        >('LocalAlloc');
    final localFree = kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('LocalFree');
    final getVolumePathNameW = kernel32
        .lookupFunction<
          Int32 Function(Pointer<Uint16>, Pointer<Uint16>, Uint32),
          int Function(Pointer<Uint16>, Pointer<Uint16>, int)
        >('GetVolumePathNameW');
    final getVolumeInformationW = kernel32
        .lookupFunction<
          Int32 Function(
            Pointer<Uint16>,
            Pointer<Uint16>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint16>,
            Uint32,
          ),
          int Function(
            Pointer<Uint16>,
            Pointer<Uint16>,
            int,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint16>,
            int,
          )
        >('GetVolumeInformationW');

    const lmemZeroInit = 0x0040;
    const bufferChars = 1024;
    final units = directory.codeUnits;
    final pathPtr = localAlloc(
      lmemZeroInit,
      (units.length + 1) * 2,
    ).cast<Uint16>();
    final volumePtr = localAlloc(lmemZeroInit, bufferChars * 2).cast<Uint16>();
    final serialPtr = localAlloc(lmemZeroInit, 4).cast<Uint32>();
    try {
      for (var i = 0; i < units.length; i++) {
        pathPtr[i] = units[i];
      }
      pathPtr[units.length] = 0;
      final ok = getVolumePathNameW(pathPtr, volumePtr, bufferChars);
      if (ok == 0) return null;
      var root = '';
      for (var i = 0; i < bufferChars && volumePtr[i] != 0; i++) {
        root += String.fromCharCode(volumePtr[i]);
      }
      if (root.isEmpty) return null;
      final infoOk = getVolumeInformationW(
        volumePtr,
        nullptr,
        0,
        serialPtr,
        nullptr,
        nullptr,
        nullptr,
        0,
      );
      if (infoOk == 0) return null;
      return '${serialPtr.value}:${root.toLowerCase()}';
    } finally {
      localFree(pathPtr.cast());
      localFree(volumePtr.cast());
      localFree(serialPtr.cast());
    }
  }

  static String _posixVolumeId(String directory) {
    for (final args in [
      ['-c', '%d', directory],
      ['-f', '%d', directory],
    ]) {
      try {
        final result = Process.runSync('stat', args);
        if (result.exitCode == 0) {
          final value = (result.stdout as String).trim();
          if (RegExp(r'^\d+$').hasMatch(value)) return 'posix:$value';
        }
      } catch (_) {
        // 尝试下一种 stat 方言。
      }
    }
    // 未知设备号：fail-closed（视为与任何目录同卷）。
    return 'posix-unknown:/';
  }
}
