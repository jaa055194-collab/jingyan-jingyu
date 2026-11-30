/// 通话原生媒体通道（阶段七，FR-32/33）。
///
/// 与 Android `VoiceCallMedia.kt` 通过 MethodChannel `jingyu/voice_call` 通信：
/// * `startCapture` / `stopCapture`：`AudioRecord` 持续采集，按能量 VAD 分句，
///   每句以 WAV bytes 通过事件 `onUtterance` 回传 Dart；
/// * `captureVisionFrame`：Camera2 单帧 + 人脸像素化 + 去 EXIF 的 JPEG，
///   同时回传重编码后的长边供宿主交叉校验。
///
/// 本类**不播放任何声音**；Dart 侧只做有界校验与诚实状态映射。测试注入
/// [VoiceCallMediaPlatform] 的 fake，不触真实平台通道。
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 开始采集的结果。
enum VoiceCaptureStart {
  /// 采集已开始。
  started,

  /// 用户拒绝了麦克风权限（不会再次弹窗直到用户主动重试）。
  permissionDenied,

  /// 设备/通道不可用（例如没有 AudioRecord 或原生出错）。
  unavailable,
}

/// 抓取一张脱敏画面帧的结果。
sealed class VisionFrameCapture {
  const VisionFrameCapture();
}

/// 成功：有界 JPEG/PNG bytes 与重编码后的长边。
class VisionFrameCaptured extends VisionFrameCapture {
  const VisionFrameCaptured({
    required this.bytes,
    required this.mime,
    required this.longEdge,
  });

  final Uint8List bytes;
  final String mime;

  /// 重编码后的实际长边（≤[maxVoiceImageEdge]）。
  final int longEdge;
}

/// 相机权限被拒绝：不发送任何画面。
class VisionFramePermissionDenied extends VisionFrameCapture {
  const VisionFramePermissionDenied();
}

/// 相机/人脸处理不可用：不伪造画面。
class VisionFrameUnavailable extends VisionFrameCapture {
  const VisionFrameUnavailable(this.reason);

  /// 稳定的机器可读原因（`busy`/`timeout`/`camera_unavailable`/`invalid_result`）。
  final String reason;
}

/// 可注入的原生媒体抽象。
abstract interface class VoiceCallMediaPlatform {
  /// 采集到的每一句 WAV bytes（只在内存流转，不落盘）。
  Stream<Uint8List> get utterances;

  /// 请求麦克风权限并开始持续采集。
  Future<VoiceCaptureStart> startCapture();

  /// 立即停止采集并释放 `AudioRecord`；重复调用安全。
  Future<void> stopCapture();

  /// 抓取并脱敏一张画面帧；权限拒绝/不可用都如实返回。
  Future<VisionFrameCapture> captureVisionFrame();

  /// 释放通道监听与采集。页面 dispose 时调用。
  Future<void> dispose();
}

/// MethodChannel 实现。
class MethodChannelVoiceCallMedia implements VoiceCallMediaPlatform {
  MethodChannelVoiceCallMedia({
    MethodChannel? channel,
    this.captureTimeout = const Duration(seconds: 15),
  }) : _channel = channel ?? defaultChannel;

  /// 与 MainActivity 约定的通道名。
  static const MethodChannel defaultChannel = MethodChannel('jingyu/voice_call');

  /// 原生事件：一句 WAV。
  static const String utteranceEvent = 'onUtterance';

  final MethodChannel _channel;

  /// 单帧抓取的超时（相机打开 + 拍照 + 脱敏）。
  final Duration captureTimeout;

  final StreamController<Uint8List> _utterances =
      StreamController<Uint8List>.broadcast();
  bool _handlerInstalled = false;
  bool _disposed = false;

  @override
  Stream<Uint8List> get utterances => _utterances.stream;

  void _installHandler() {
    if (_handlerInstalled || _disposed) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_onNativeCall);
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != utteranceEvent) return;
    final arguments = call.arguments;
    if (arguments is! Map) return;
    final raw = arguments['bytes'];
    if (raw is! Uint8List ||
        raw.isEmpty ||
        raw.length > maxVoiceUtteranceBytes ||
        !_looksLikeWav(raw)) {
      // 原生数据不可信时丢弃，不把垃圾字节发给宿主。
      return;
    }
    if (!_utterances.isClosed) _utterances.add(raw);
  }

  static bool _looksLikeWav(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x41 && // A
      bytes[10] == 0x56 && // V
      bytes[11] == 0x45; // E

  @override
  Future<VoiceCaptureStart> startCapture() async {
    if (_disposed) return VoiceCaptureStart.unavailable;
    _installHandler();
    final Object? raw;
    try {
      raw = await _channel.invokeMethod<Object?>('startCapture');
    } on PlatformException {
      return VoiceCaptureStart.unavailable;
    } on MissingPluginException {
      return VoiceCaptureStart.unavailable;
    }
    if (raw is! Map) return VoiceCaptureStart.unavailable;
    if (raw['ok'] == true) return VoiceCaptureStart.started;
    return switch (raw['reason']) {
      'permission_denied' => VoiceCaptureStart.permissionDenied,
      _ => VoiceCaptureStart.unavailable,
    };
  }

  @override
  Future<void> stopCapture() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('stopCapture');
    } on PlatformException {
      // 停止失败不改变页面已结束的事实；原生侧仍会在 onDestroy 释放。
    } on MissingPluginException {
      // 测试/桌面环境没有原生实现。
    }
  }

  @override
  Future<VisionFrameCapture> captureVisionFrame() async {
    if (_disposed) {
      return const VisionFrameUnavailable('disposed');
    }
    final Object? raw;
    try {
      raw = await _channel
          .invokeMethod<Object?>('captureVisionFrame')
          .timeout(captureTimeout);
    } on TimeoutException {
      return const VisionFrameUnavailable('timeout');
    } on PlatformException {
      return const VisionFrameUnavailable('platform_error');
    } on MissingPluginException {
      return const VisionFrameUnavailable('unavailable');
    }
    if (raw is! Map) return const VisionFrameUnavailable('invalid_result');
    if (raw['ok'] != true) {
      return switch (raw['reason']) {
        'permission_denied' => const VisionFramePermissionDenied(),
        final Object? reason when reason is String =>
          VisionFrameUnavailable(reason),
        _ => const VisionFrameUnavailable('unavailable'),
      };
    }
    final mime = raw['mime'];
    final bytes = raw['bytes'];
    final longEdge = raw['longEdge'];
    if (mime is! String ||
        !voiceVisionMimeTypes.contains(mime) ||
        bytes is! Uint8List ||
        bytes.isEmpty ||
        bytes.length > maxVoiceImageBytes ||
        longEdge is! int ||
        longEdge < 1 ||
        longEdge > maxVoiceImageEdge) {
      return const VisionFrameUnavailable('invalid_result');
    }
    final jpeg = bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xD8;
    final png =
        bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47;
    if (mime == 'image/jpeg' ? !jpeg : !png) {
      return const VisionFrameUnavailable('invalid_result');
    }
    return VisionFrameCaptured(
      bytes: bytes,
      mime: mime,
      longEdge: longEdge,
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    await stopCapture();
    _disposed = true;
    if (_handlerInstalled) {
      _handlerInstalled = false;
      _channel.setMethodCallHandler(null);
    }
    await _utterances.close();
  }
}
