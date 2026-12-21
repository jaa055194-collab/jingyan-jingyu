/// R3/A4 实际存储卷磁盘探测。
///
/// 生产装配用它替换 `AttachmentService._defaultDiskSpace()` 的“充足”兜底和
/// 独立的模拟磁盘状态，使「磁盘剩余 < 10% 暂停新上传」在真实卷上成立：
/// * Windows：`kernel32.GetDiskFreeSpaceExW`（UTF-16 路径，LocalAlloc 缓冲区）。
/// * 64 位 POSIX（Linux/macOS）：`libc.statvfs`（`f_bavail * f_frsize` 可用空间）。
/// * 其它平台/探测失败返回 null，调用方按未知处理，不拦截合法上传。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'quota.dart';

/// 解析最近一个已存在目录，避免对尚未创建的媒体目录探测失败。
String _existingDirectory(String path) {
  var current = Directory(path).absolute.path;
  for (var i = 0; i < 32; i++) {
    if (Directory(current).existsSync()) return current;
    final parent = Directory(current).parent.path;
    if (parent == current) break;
    current = parent;
  }
  return Directory.current.path;
}

/// 探测 [directory] 所在存储卷的可用/总字节数；无法探测时返回 null。
Future<({int freeBytes, int totalBytes})?> probeVolumeDiskSpace(
  String directory,
) async {
  final existing = _existingDirectory(directory);
  try {
    if (Platform.isWindows) return _windowsDiskSpace(existing);
    if (Platform.isLinux || Platform.isMacOS) return _posixDiskSpace(existing);
  } catch (_) {
    // 探测失败按未知处理，绝不因探针不可用拦住合法上传。
  }
  return null;
}

({int freeBytes, int totalBytes})? _windowsDiskSpace(String directory) {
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
  final getDiskFreeSpaceExW = kernel32
      .lookupFunction<
        Int32 Function(
          Pointer<Uint16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Uint16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');

  const lmemZeroInit = 0x0040;
  final units = directory.codeUnits;
  final pathPtr = localAlloc(lmemZeroInit, (units.length + 1) * 2).cast<Uint16>();
  final freePtr = localAlloc(lmemZeroInit, 8).cast<Uint64>();
  final totalPtr = localAlloc(lmemZeroInit, 8).cast<Uint64>();
  final totalFreePtr = localAlloc(lmemZeroInit, 8).cast<Uint64>();
  try {
    for (var i = 0; i < units.length; i++) {
      pathPtr[i] = units[i];
    }
    pathPtr[units.length] = 0;
    final ok = getDiskFreeSpaceExW(pathPtr, freePtr, totalPtr, totalFreePtr);
    if (ok == 0) return null;
    final freeBytes = freePtr.value;
    final totalBytes = totalPtr.value;
    if (totalBytes <= 0 || freeBytes > totalBytes) return null;
    return (freeBytes: freeBytes, totalBytes: totalBytes);
  } finally {
    localFree(pathPtr.cast());
    localFree(freePtr.cast());
    localFree(totalPtr.cast());
    localFree(totalFreePtr.cast());
  }
}

({int freeBytes, int totalBytes})? _posixDiskSpace(String directory) {
  if (sizeOf<IntPtr>() != 8) return null;
  final libc = DynamicLibrary.process();
  final malloc = libc
      .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>(
        'malloc',
      );
  final free = libc
      .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
        'free',
      );
  final statvfs = libc
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Void>),
        int Function(Pointer<Uint8>, Pointer<Void>)
      >('statvfs');
  final pathBytes = utf8.encode(directory);
  final pathPtr = malloc(pathBytes.length + 1).cast<Uint8>();
  final buf = malloc(256);
  try {
    for (var i = 0; i < pathBytes.length; i++) {
      pathPtr[i] = pathBytes[i];
    }
    pathPtr[pathBytes.length] = 0;
    if (statvfs(pathPtr, buf) != 0) return null;
    // 64-bit Linux/macOS struct statvfs starts with:
    // unsigned long f_bsize, f_frsize; fsblkcnt_t f_blocks, f_bfree, f_bavail.
    final words = buf.cast<Uint64>();
    final blockSize = words[0];
    final fragmentSize = words[1];
    final blocks = words[2];
    final available = words[4];
    final unit = fragmentSize != 0 ? fragmentSize : blockSize;
    if (unit == 0 || blocks == 0) return null;
    final totalBytes = blocks * unit;
    final freeBytes = available * unit;
    if (totalBytes <= 0 || freeBytes > totalBytes) return null;
    return (freeBytes: freeBytes, totalBytes: totalBytes);
  } finally {
    free(pathPtr.cast());
    free(buf);
  }
}

/// 带短 TTL 缓存的生产磁盘探针；探测失败回退未知（1/1，不触发磁盘告警）。
QuotaDiskProbe volumeDiskProbe(
  String directory, {
  Duration cacheTtl = const Duration(seconds: 5),
}) {
  ({int freeBytes, int totalBytes})? cached;
  DateTime? cachedAt;
  return () async {
    final now = DateTime.now();
    if (cached != null &&
        cachedAt != null &&
        now.difference(cachedAt!) < cacheTtl) {
      return cached!;
    }
    final probed = await probeVolumeDiskSpace(directory);
    if (probed != null) {
      cached = probed;
      cachedAt = now;
      return probed;
    }
    return (freeBytes: 1, totalBytes: 1);
  };
}
