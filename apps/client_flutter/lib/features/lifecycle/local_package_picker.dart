import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;

import '../../platform/native_platform.dart';

/// A local account package zip the user explicitly chose to open.
/// Only display metadata plus the bytes needed for the bounded upload live
/// here; a native path is never exposed to the caller.
class PickedLocalPackage {
  const PickedLocalPackage({required this.name, required this.bytes});
  final String name;
  final Uint8List bytes;
}

/// Explicit local open boundary for the v2 recovery flow. Implementations
/// return null when the user cancels and must never expose an absolute path
/// or keep the picked file alive longer than the read.
abstract interface class LocalPackagePicker {
  Future<PickedLocalPackage?> pick();
}

/// Platform bridge implementation. The system document picker is the only
/// reader; the picked bytes stay in memory and a picker-owned temporary copy
/// is deleted immediately after the bounded read.
class NativeLocalPackagePicker implements LocalPackagePicker {
  NativeLocalPackagePicker(
    this.platform, {
    this.maxBytes = NativePlatform.maxAccountPackageBytes,
  }) : assert(maxBytes > 0);

  final NativePlatform platform;
  final int maxBytes;

  @override
  Future<PickedLocalPackage?> pick() async {
    PickedAttachment? picked;
    try {
      picked = await platform.pickAttachment('file', mime: 'application/zip');
    } on PlatformException catch (error) {
      throw LocalPackageOpenException('本机文件选择不可用（${error.code}），未开始导入。');
    } on FormatException {
      throw const LocalPackageOpenException('本机文件选择不可用，未开始导入。');
    }
    if (picked == null) return null;
    final file = File(picked.path);
    try {
      final length = await file.length();
      if (length < 1 || length > maxBytes) {
        throw const LocalPackageOpenException('所选账号包不可用或超过本机读取上限。');
      }
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty || bytes.length > maxBytes) {
        throw const LocalPackageOpenException('所选账号包不可用或超过本机读取上限。');
      }
      return PickedLocalPackage(name: _displayName(picked.name), bytes: bytes);
    } on LocalPackageOpenException {
      rethrow;
    } on FileSystemException {
      throw const LocalPackageOpenException('所选账号包不可读，未开始导入。');
    } finally {
      if (picked.temporary) {
        try {
          await file.delete();
        } on Object {
          // Deleting the picker-owned cache copy is best-effort only.
        }
      }
    }
  }

  /// A bounded display name: no separators, no control characters, no path.
  static String _displayName(String raw) {
    final name = raw.trim();
    final safe = name
        .replaceAll('/', '')
        .replaceAll(r'\', '')
        .replaceAll('\n', '')
        .replaceAll('\r', '');
    if (safe.isEmpty) return '账号包.zip';
    return safe.length > 120 ? safe.substring(safe.length - 120) : safe;
  }
}

/// Failure that is safe to show: no path, no file content, no secret.
class LocalPackageOpenException implements Exception {
  const LocalPackageOpenException(this.message);
  final String message;
  @override
  String toString() => message;
}
