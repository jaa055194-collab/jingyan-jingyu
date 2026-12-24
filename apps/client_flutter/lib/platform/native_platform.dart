import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

class NativePlatform implements NativeLockAuth {
  static const channel = MethodChannel('jingyu/platform');
  static const int maxBackupFileBytes = 4 * 1024 * 1024;

  /// R3/E1: the v2 account package is a zip, not the v1 JSON envelope. The
  /// flow's in-memory budget is 768 MiB; the platform bridge must accept that
  /// destination type and bound. Older callers keep the 4 MiB JSON limit.
  static const int maxAccountPackageBytes = 768 * 1024 * 1024;

  /// Writes [bytes] only after the user explicitly chooses a destination in the
  /// platform save dialog. Returns display metadata, never a native path.
  ///
  /// [mime] selects the destination type. The account package is the only
  /// caller that passes `application/zip`; every other caller keeps the
  /// historical `application/json` default and its 4 MiB limit.
  Future<PlatformSavedFile?> saveBackupFile({
    required String suggestedName,
    required List<int> bytes,
    String mime = 'application/json',
  }) => _saveFile(
    suggestedName: suggestedName,
    bytes: bytes,
    mime: mime,
    maxBytes: mime == 'application/zip'
        ? maxAccountPackageBytes
        : maxBackupFileBytes,
  );

  /// Same explicit local-save boundary as [saveBackupFile], for a PNG this
  /// client rendered itself (CR-03 / REQ-118 report share image).
  ///
  /// The platform document picker is the only writer: this never shares
  /// anything, never posts to moments and never stores the file beyond what
  /// the user picked. Returns null when the user cancels the dialog.
  Future<PlatformSavedFile?> saveImageFile({
    required String suggestedName,
    required List<int> bytes,
  }) =>
      _saveFile(suggestedName: suggestedName, bytes: bytes, mime: 'image/png');

  /// Saves a plugin-generated OOXML document through the same system picker.
  /// The Android channel, not the plugin, owns the destination URI and bytes.
  Future<PlatformSavedFile?> saveDocumentFile({
    required String suggestedName,
    required List<int> bytes,
    required String mime,
  }) => _saveFile(suggestedName: suggestedName, bytes: bytes, mime: mime);

  /// R3/A3 第一阶段：打开系统文档选择器，返回不透明保存目标句柄；用户取消返回 null。
  ///
  /// 此时**尚未复制任何字节**。调用方必须在选择器返回后、调用
  /// [completeStagedSave] 前，重新核验当前账号、引用权限与下载版本；不通过时
  /// 调用 [cancelStagedSave] 清理本次创建的目标文档。只有暂存文件路径、建议
  /// 文件名与 MIME 经过 MethodChannel；暂存文件必须是 `ContentDownloader`
  /// 产出的 `v<version>-<sha256>`（位于 `content_refs/`）。
  Future<String?> pickStagedSaveDestination({
    required String path,
    required String suggestedName,
    required String mime,
  }) async {
    final validated = _validateStagedRequest(
      path: path,
      suggestedName: suggestedName,
      mime: mime,
    );
    final int stagedBytes;
    try {
      stagedBytes = await File(validated.path).length();
    } on FileSystemException {
      throw const FormatException('暂存文件不可用');
    }
    if (stagedBytes < 1 || stagedBytes > maxStagedFileBytes) {
      throw const FormatException('暂存文件不可用');
    }
    final raw = await invoke<Object?>('pickStagedSaveDestination', {
      'path': validated.path,
      'suggestedName': validated.name,
      'mime': validated.mime,
    });
    if (raw == null) return null;
    if (raw is! String || !_handlePattern.hasMatch(raw)) {
      throw const FormatException('保存目标无效');
    }
    return raw;
  }

  /// R3/A3 第二阶段：在调用方完成选择器返回后的权限/版本复核后，把已校验的
  /// app 私有暂存文件流式复制到 [handle] 对应的目标文档。
  ///
  /// 原生侧在复制前再次确认源文件仍是同一暂存文件且大小未变，关闭输出流并核对
  /// 目标大小后才报告成功；失败时尽力清理本次创建的目标文档。
  Future<PlatformSavedFile> completeStagedSave(String handle) async {
    _validateHandle(handle);
    final raw = await invoke<Object?>('completeStagedSave', {'handle': handle});
    if (raw is! Map) throw const FormatException('保存结果无效');
    final name = raw['name'];
    final written = raw['bytes'];
    if (name is! String ||
        name.trim().isEmpty ||
        name.contains('/') ||
        name.contains(r'\') ||
        name.codeUnits.any((unit) => unit < 0x20) ||
        written is! int ||
        written < 1 ||
        written > maxStagedFileBytes) {
      throw const FormatException('保存结果无效');
    }
    return PlatformSavedFile(name: name.trim(), bytes: written);
  }

  /// R3/A3：取消尚未提交的保存目标（例如选择器返回后发现已切号/撤权/离线），
  /// 尽力删除本次创建的空目标文档并释放句柄。
  Future<bool> cancelStagedSave(String handle) async {
    _validateHandle(handle);
    return await invoke<bool>('cancelStagedSave', {'handle': handle}) == true;
  }

  /// R3/A3: 通过 FileProvider 临时读授权 + 系统分享面板分享一个已校验暂存文件。
  ///
  /// 返回是否已调起系统分享面板；文件字节不经过 MethodChannel。
  Future<bool> shareStagedFile({
    required String path,
    required String suggestedName,
    required String mime,
  }) async {
    final validated = _validateStagedRequest(
      path: path,
      suggestedName: suggestedName,
      mime: mime,
    );
    return await invoke<bool>('shareStagedFile', {
          'path': validated.path,
          'suggestedName': validated.name,
          'mime': validated.mime,
        }) ==
        true;
  }

  /// 普通文件下载上限（与 A2 `ContentDownloadLimits.maxBytes` 一致）。
  static const int maxStagedFileBytes = 128 * 1024 * 1024;

  /// 暂存文件名：`v<version>-<64 位小写 sha256>`，由 `ContentDownloader` 生成。
  static final RegExp _stagedNamePattern = RegExp(
    r'^v[1-9][0-9]*-[0-9a-f]{64}$',
  );
  static final RegExp _mimePattern = RegExp(
    r'^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}/[a-z0-9][a-z0-9!#$&^_.+-]{0,63}$',
  );

  /// 原生返回的保存目标句柄：32 位小写十六进制 UUID（不携带路径或 URI）。
  static final RegExp _handlePattern = RegExp(r'^[0-9a-f]{32}$');

  static void _validateHandle(String handle) {
    if (!_handlePattern.hasMatch(handle)) {
      throw ArgumentError.value(handle, 'handle', '保存目标句柄无效');
    }
  }

  static ({String path, String name, String mime}) _validateStagedRequest({
    required String path,
    required String suggestedName,
    required String mime,
  }) {
    if (path.isEmpty ||
        path.length > 1024 ||
        path.contains('\u0000') ||
        !Uri.file(path).isAbsolute) {
      throw ArgumentError.value(path, 'path', '暂存文件路径无效');
    }
    final segments = path.split(RegExp(r'[/\\]'));
    if (segments.length < 3 ||
        !segments.contains('content_refs') ||
        !_stagedNamePattern.hasMatch(segments.last)) {
      throw ArgumentError.value(path, 'path', '仅允许保存或分享已校验的附件暂存文件');
    }
    final trimmedName = suggestedName.trim();
    if (trimmedName.isEmpty ||
        trimmedName.length > 120 ||
        trimmedName.contains('/') ||
        trimmedName.contains(r'\') ||
        trimmedName == '.' ||
        trimmedName == '..' ||
        trimmedName.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw ArgumentError.value(suggestedName, 'suggestedName');
    }
    final normalizedMime = mime.trim().toLowerCase();
    if (normalizedMime.isEmpty ||
        normalizedMime.length > 129 ||
        normalizedMime.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw ArgumentError.value(mime, 'mime');
    }
    return (
      path: path,
      name: trimmedName,
      mime: _mimePattern.hasMatch(normalizedMime)
          ? normalizedMime
          : 'application/octet-stream',
    );
  }

  /// Shared explicit-save implementation: a plain display name, a non-empty
  /// bounded byte payload, and a name/size echoed back by the platform.
  /// [mime] only tells the document picker which destination type to show; the
  /// backup caller keeps the historical JSON type and limits.
  Future<PlatformSavedFile?> _saveFile({
    required String suggestedName,
    required List<int> bytes,
    required String mime,
    int maxBytes = maxBackupFileBytes,
  }) async {
    if (suggestedName.trim().isEmpty ||
        suggestedName.contains('/') ||
        suggestedName.contains(r'\') ||
        suggestedName.codeUnits.any((unit) => unit < 0x20)) {
      throw ArgumentError.value(suggestedName, 'suggestedName');
    }
    if (bytes.isEmpty || bytes.length > maxBytes) {
      throw ArgumentError.value(bytes.length, 'bytes');
    }
    final raw = await invoke<Object?>('saveBackupFile', {
      'suggestedName': suggestedName,
      'bytes': Uint8List.fromList(bytes),
      'maxBytes': maxBytes,
      'mime': mime,
    });
    if (raw == null) return null;
    if (raw is! Map) throw const FormatException('保存结果无效');
    final name = raw['name'];
    final written = raw['bytes'];
    if (name is! String ||
        name.trim().isEmpty ||
        name.contains('/') ||
        name.contains(r'\') ||
        name.codeUnits.any((unit) => unit < 0x20) ||
        written is! int ||
        written != bytes.length) {
      throw const FormatException('保存结果无效');
    }
    return PlatformSavedFile(name: name.trim(), bytes: written);
  }

  Future<bool> playVoiceMessage({
    required int requestId,
    required int epoch,
    required Uint8List bytes,
  }) async =>
      await invoke<bool>('playVoiceMessage', {
        'requestId': requestId,
        'epoch': epoch,
        'bytes': bytes,
      }) ==
      true;

  Future<void> stopVoiceMessage(int requestId) =>
      invoke<void>('stopVoiceMessage', {'requestId': requestId});

  /// Starts one foreground voice recording (16 kHz mono 16-bit PCM). Returns
  /// false when the user denied the microphone permission or the platform
  /// refused to start; a platform failure is reported as [FormatException].
  Future<bool> startVoiceRecording() async {
    try {
      return await invoke<bool>('startVoiceRecording') == true;
    } on PlatformException catch (error) {
      throw FormatException('无法开始录音（${error.code}）');
    }
  }

  /// Stops the current recording and returns the bounded WAV clip, or null when
  /// nothing was recorded (already stopped/cancelled, or no samples).
  Future<VoiceClip?> stopVoiceRecording() async {
    final Object? raw;
    try {
      raw = await invoke<Object?>('stopVoiceRecording');
    } on PlatformException catch (error) {
      throw FormatException('无法结束录音（${error.code}）');
    }
    if (raw == null) return null;
    return VoiceClip.fromPlatform(raw);
  }

  /// Cancels without producing media, releasing the microphone.
  Future<void> cancelVoiceRecording() async {
    try {
      await invoke<void>('cancelVoiceRecording');
    } on PlatformException catch (error) {
      throw FormatException('无法取消录音（${error.code}）');
    }
  }

  Future<T?> invoke<T>(String method, [Map<String, Object?>? arguments]) =>
      channel.invokeMethod<T>(method, arguments);

  /// App-private no-backup directory for public, reproducible GGUF weights.
  Future<Directory> localModelDirectory() async {
    final raw = await invoke<String>('getLocalModelDirectory');
    if (raw == null ||
        raw.contains('\u0000') ||
        !Uri.file(raw).isAbsolute ||
        !Directory(raw).isAbsolute) {
      throw const FormatException('本机模型目录无效');
    }
    return Directory(raw);
  }

  Future<int> localModelFreeSpace(Directory directory) async {
    if (!directory.isAbsolute) {
      throw const FormatException('本机模型目录无效');
    }
    final bytes = await invoke<int>('getLocalModelFreeSpace');
    if (bytes == null || bytes < 0) {
      throw const FormatException('本机可用空间无效');
    }
    return bytes;
  }

  /// 已安装版本（Android 包管理器读取），用于与服务器上的安装包比较。
  Future<InstalledAppVersion> appVersion() async {
    final raw = await invoke<Object?>('getAppVersion');
    if (raw is! Map) throw const FormatException('本机版本无效');
    final name = raw['versionName'];
    final code = raw['versionCode'];
    if (name is! String || code is! int || code < 1) {
      throw const FormatException('本机版本无效');
    }
    return InstalledAppVersion(versionName: name, versionCode: code);
  }

  /// App-private 下载目录：应用内更新只把安装包写在这里。
  Future<Directory> appUpdateDirectory() async {
    final raw = await invoke<String>('getAppUpdateDirectory');
    if (raw == null ||
        raw.contains('\u0000') ||
        !Uri.file(raw).isAbsolute ||
        !Directory(raw).isAbsolute) {
      throw const FormatException('下载目录无效');
    }
    return Directory(raw);
  }

  /// 下载目录所在分区的可用字节数。
  Future<int> appUpdateFreeSpace() async {
    final bytes = await invoke<int>('getAppUpdateFreeSpace');
    if (bytes == null || bytes < 0) {
      throw const FormatException('本机可用空间无效');
    }
    return bytes;
  }

  /// Android 8+ 的"安装未知应用"授权；未授权时安装程序会被系统拒绝。
  Future<bool> canInstallPackages() async =>
      await invoke<bool>('canInstallPackages') == true;

  /// 打开本应用的"安装未知应用"设置页；返回是否成功打开。
  Future<bool> openInstallPackagesSettings() async =>
      await invoke<bool>('openInstallPackagesSettings') == true;

  /// 用系统安装程序安装已下载的安装包。返回结果而不是布尔值：
  /// 未授权、找不到安装程序与已调起安装是三种必须区分的状态。
  Future<ApkInstallLaunch> installApk(File file) async {
    if (!file.isAbsolute || !file.path.endsWith('.apk')) {
      throw const FormatException('安装包路径无效');
    }
    final raw = await invoke<String>('installApk', {'path': file.path});
    switch (raw) {
      case 'started':
        return ApkInstallLaunch.started;
      case 'permission_required':
        return ApkInstallLaunch.permissionRequired;
      case 'unavailable':
        return ApkInstallLaunch.unavailable;
      default:
        throw const FormatException('安装结果无效');
    }
  }

  @override
  Future<bool> enrollPin(String pin) async {
    await invoke<void>('configurePin', {'pin': pin});
    return true;
  }

  @override
  Future<bool> verifyPin(String pin) async =>
      await invoke<bool>('unlockPin', {'pin': pin}) ?? false;
  @override
  Future<bool> authenticateBiometric() async =>
      await invoke<bool>('unlockBiometric') ?? false;
  @override
  Future<void> removePin() async {
    await invoke<void>('removePin');
  }

  /// Opens the platform picker. Returns a local readable path or null when the
  /// user cancels; the caller owns validation and lifetime of the selected file.
  ///
  /// [mime] optionally narrows the system document picker's destination type
  /// (R3/E1 recovery uses `application/zip` for the v2 account package). The
  /// value is validated like every other wire mime; existing callers keep the
  /// historical `*/*` / `image/*` behavior unchanged.
  Future<PickedAttachment?> pickAttachment(String kind, {String? mime}) async {
    if (kind != 'image' && kind != 'file') {
      throw const FormatException('不支持的附件类型');
    }
    String? validated;
    if (mime != null) {
      final normalized = mime.trim().toLowerCase();
      if (normalized.isEmpty ||
          normalized.length > 129 ||
          normalized.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
        throw const FormatException('不支持的附件类型');
      }
      validated = normalized;
    }
    final raw = await invoke<Object?>('pickAttachment', {
      'kind': kind,
      'mime': ?validated,
    });
    if (raw == null) return null;
    if (raw is! Map) throw const FormatException('所选文件不可用');
    final path = raw['path'];
    final name = raw['name'];
    if (path is! String ||
        path.trim().isEmpty ||
        name is! String ||
        name.trim().isEmpty) {
      throw const FormatException('所选文件不可用');
    }
    final pickedMime = raw['mime'];
    return PickedAttachment(
      path: path,
      name: name,
      mime: pickedMime is String ? pickedMime : null,
      temporary: raw['temporary'] == true,
    );
  }
}

class PlatformSavedFile {
  const PlatformSavedFile({required this.name, required this.bytes});
  final String name;
  final int bytes;
}

/// One finished voice recording produced by the Android AudioRecord channel.
/// The bytes are a self-contained 44-byte-header WAV and are validated here
/// before the upload flow sees them.
class VoiceClip {
  const VoiceClip({
    required this.bytes,
    required this.durationMs,
    required this.sampleRate,
  });

  static const int sampleRateHz = 16000;
  static const int maxBytes = 2 * 1024 * 1024;
  static const int maxDurationMs = 60000;
  static const int headerBytes = 44;

  final Uint8List bytes;
  final int durationMs;
  final int sampleRate;

  factory VoiceClip.fromPlatform(Object? raw) {
    const invalid = FormatException('录音结果无效');
    if (raw is! Map) throw invalid;
    const keys = {'bytes', 'durationMs', 'sampleRate'};
    if (raw.length != keys.length || !raw.keys.every(keys.contains)) {
      throw invalid;
    }
    final bytes = raw['bytes'];
    final durationMs = raw['durationMs'];
    final sampleRate = raw['sampleRate'];
    if (bytes is! Uint8List ||
        bytes.length <= headerBytes ||
        bytes.length > maxBytes ||
        durationMs is! int ||
        durationMs < 1 ||
        durationMs > maxDurationMs ||
        sampleRate is! int ||
        sampleRate != sampleRateHz ||
        !_isWave(bytes, durationMs)) {
      throw invalid;
    }
    return VoiceClip(
      bytes: bytes.asUnmodifiableView(),
      durationMs: durationMs,
      sampleRate: sampleRate,
    );
  }

  /// Canonical PCM WAV: RIFF/WAVE, one 16-byte `fmt ` chunk (PCM, mono,
  /// 16 kHz, 16-bit) and a `data` chunk matching the payload length.
  static bool _isWave(Uint8List bytes, int durationMs) {
    if (bytes.length < headerBytes + 2) return false;
    final view = ByteData.sublistView(bytes);
    // WAV chunks are little-endian; the four ASCII tags read the same either way.
    bool tag(int offset, int value) => view.getUint32(offset) == value;
    int u16(int offset) => view.getUint16(offset, Endian.little);
    bool u32(int offset, int value) =>
        view.getUint32(offset, Endian.little) == value;
    final dataBytes = view.getUint32(40, Endian.little);
    return tag(0, 0x52494646) &&
        u32(4, bytes.length - 8) &&
        tag(8, 0x57415645) &&
        tag(12, 0x666d7420) &&
        u32(16, 16) &&
        u16(20) == 1 &&
        u16(22) == 1 &&
        u32(24, sampleRateHz) &&
        u32(28, sampleRateHz * 2) &&
        u16(32) == 2 &&
        u16(34) == 16 &&
        tag(36, 0x64617461) &&
        dataBytes == bytes.length - headerBytes &&
        dataBytes % 2 == 0 &&
        (dataBytes ~/ 2) * 1000 ~/ sampleRateHz == durationMs;
  }
}

class PickedAttachment {
  const PickedAttachment({
    required this.path,
    required this.name,
    this.mime,
    this.temporary = false,
  });
  final String path;
  final String name;
  final String? mime;

  /// True for a picker-owned cache copy that the app must delete after use.
  final bool temporary;
}

/// 已安装应用版本（Android PackageManager）。
class InstalledAppVersion {
  const InstalledAppVersion({
    required this.versionName,
    required this.versionCode,
  });

  final String versionName;
  final int versionCode;

  String get label => '$versionName ($versionCode)';
}

/// 调起系统安装程序的结果。
enum ApkInstallLaunch {
  /// 已把安装包交给系统安装程序，用户需在系统界面确认。
  started,

  /// 需要先在本应用的"安装未知应用"设置里授权。
  permissionRequired,

  /// 系统没有可用的安装程序，或文件不可读。
  unavailable,
}
