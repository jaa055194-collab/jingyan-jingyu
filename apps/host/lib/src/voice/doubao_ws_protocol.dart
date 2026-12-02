/// 豆包（火山引擎）v3 二进制 WebSocket 协议编解码（TTS/ASR 共用）。
///
/// 依据官方文档与官方示例（2026-11-29 静音探针实测通过）：
/// * 4 字节头：version/header_size、message_type/flags、serialization/compression；
/// * `WithEvent(0b0100)` 帧后依次为 event(int32)、连接事件的 connect_id 或
///   会话事件的 session_id（uint32 长度 + UTF-8）、payload 长度 + payload；
/// * 序号帧（PositiveSeq=1 / NegativeSeq=3）在 event 之前先放 sequence(int32)；
/// * 音频帧/响应帧的 payload 长度字段为 uint32 大端，audio-only 响应只带 payload；
/// * 错误帧：header + error_code(uint32) + payload 长度 + payload；
/// * compression=1 时 payload 为 gzip；整数一律大端。
///
/// 该协议只承载厂商端点与帧布局事实，不含任何密钥；密钥由调用方在内存中
/// 通过握手头注入，绝不进入日志或错误文本。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 消息类型（header 第二字节高 4 位）。
abstract final class DoubaoMessageType {
  static const int fullClientRequest = 0x1;
  static const int audioOnlyRequest = 0x2;
  static const int fullServerResponse = 0x9;
  static const int audioOnlyServer = 0xB;
  static const int error = 0xF;
}

/// message type specific flags（header 第二字节低 4 位）。
abstract final class DoubaoMessageFlags {
  static const int noSequence = 0;
  static const int positiveSequence = 1;
  static const int lastNoSequence = 2;
  static const int negativeSequence = 3;
  static const int withEvent = 4;
}

/// 事件号（官方 EventType）。
abstract final class DoubaoEventType {
  static const int startConnection = 1;
  static const int finishConnection = 2;
  static const int connectionStarted = 50;
  static const int connectionFailed = 51;
  static const int connectionFinished = 52;

  static const int startSession = 100;
  static const int cancelSession = 101;
  static const int finishSession = 102;
  static const int sessionStarted = 150;
  static const int sessionCanceled = 151;
  static const int sessionFinished = 152;
  static const int sessionFailed = 153;
  static const int usageResponse = 154;

  static const int taskRequest = 200;

  static const int ttsSentenceStart = 350;
  static const int ttsSentenceEnd = 351;
  static const int ttsResponse = 352;
  static const int ttsSubtitle = 364;

  static const Set<int> connectionEvents = {
    startConnection,
    finishConnection,
    connectionStarted,
    connectionFailed,
    connectionFinished,
  };
}

/// 解出的一帧。
class DoubaoFrame {
  const DoubaoFrame({
    required this.messageType,
    required this.flags,
    this.event,
    this.sessionId,
    this.connectId,
    this.sequence,
    this.errorCode,
    required this.payload,
  });

  final int messageType;
  final int flags;
  final int? event;
  final String? sessionId;
  final String? connectId;
  final int? sequence;
  final int? errorCode;
  final Uint8List payload;

  bool get isError => messageType == DoubaoMessageType.error;

  bool get isAudio => messageType == DoubaoMessageType.audioOnlyServer;

  bool get isFullResponse => messageType == DoubaoMessageType.fullServerResponse;

  /// 末包标记（负序号 / last-no-seq）。
  bool get isLast => (flags & DoubaoMessageFlags.lastNoSequence) != 0;

  bool get hasEvent => (flags & DoubaoMessageFlags.withEvent) != 0;

  Map<String, Object?> payloadJson() {
    if (payload.isEmpty) return const <String, Object?>{};
    final decoded = jsonDecode(utf8.decode(payload));
    if (decoded is! Map) throw const FormatException('payload 不是对象');
    return decoded.cast<String, Object?>();
  }
}

/// 帧编解码。
abstract final class DoubaoBinaryProtocol {
  static const int _headerBytes = 4;

  static Uint8List _u32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  static Uint8List _i32(int value) {
    final data = ByteData(4)..setInt32(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  static Uint8List _header({
    required int messageType,
    required int flags,
    required bool jsonPayload,
    required bool compressed,
  }) {
    final serialization = jsonPayload ? 1 : 0;
    final compression = compressed ? 1 : 0;
    return Uint8List.fromList([
      (1 << 4) | 1, // version 1, header size 4 bytes
      (messageType << 4) | (flags & 0x0F),
      (serialization << 4) | compression,
      0,
    ]);
  }

  /// 编码带事件的客户端请求帧（建连/开会话/任务/结束会话/结束连接）。
  ///
  /// 连接事件（StartConnection/FinishConnection）不携带 session id；会话事件
  /// 携带调用方生成的 session id。
  static Uint8List encodeEvent({
    required int event,
    String sessionId = '',
    Map<String, Object?> payload = const {},
    int messageType = DoubaoMessageType.fullClientRequest,
  }) {
    final body = utf8.encode(jsonEncode(payload));
    final sid = utf8.encode(sessionId);
    final builder = BytesBuilder(copy: false)
      ..add(
        _header(
          messageType: messageType,
          flags: DoubaoMessageFlags.withEvent,
          jsonPayload: true,
          compressed: false,
        ),
      )
      ..add(_i32(event));
    if (!DoubaoEventType.connectionEvents.contains(event)) {
      builder
        ..add(_u32(sid.length))
        ..add(sid);
    }
    builder
      ..add(_u32(body.length))
      ..add(body);
    return builder.takeBytes();
  }

  /// 编码带序号的 JSON full client request（ASR 的元数据包）。
  ///
  /// 官方 ASR 示例首包为 `FullClientRequest + PositiveSeq + JSON + gzip`。
  static Uint8List encodeJsonRequest({
    required Uint8List payload,
    required int sequence,
    bool compressed = false,
  }) {
    final bytes = compressed ? gzip.encode(payload) : payload;
    final builder = BytesBuilder(copy: false)
      ..add(
        _header(
          messageType: DoubaoMessageType.fullClientRequest,
          flags: DoubaoMessageFlags.positiveSequence,
          jsonPayload: true,
          compressed: compressed,
        ),
      )
      ..add(_i32(sequence))
      ..add(_u32(bytes.length))
      ..add(bytes);
    return builder.takeBytes();
  }

  /// 编码 audio-only 客户端请求帧（ASR 流式音频）。
  ///
  /// [last] 为 true 时使用负序号与末包标记（与官方示例一致）；[compressed]
  /// 为 true 时 payload 先 gzip（ASR 官方示例默认 gzip）。
  static Uint8List encodeAudio({
    required Uint8List payload,
    required int sequence,
    bool last = false,
    bool compressed = false,
  }) {
    final flags = last
        ? DoubaoMessageFlags.negativeSequence
        : DoubaoMessageFlags.positiveSequence;
    final bytes = compressed ? gzip.encode(payload) : payload;
    final builder = BytesBuilder(copy: false)
      ..add(
        _header(
          messageType: DoubaoMessageType.audioOnlyRequest,
          flags: flags,
          jsonPayload: false,
          compressed: compressed,
        ),
      )
      ..add(_i32(last ? -sequence : sequence))
      ..add(_u32(bytes.length))
      ..add(bytes);
    return builder.takeBytes();
  }

  /// 解码服务端帧（全量响应 / 音频 / 错误）。无法识别的输入抛
  /// [FormatException]，不泄漏 payload 内容。
  static DoubaoFrame decodeFrame(Uint8List bytes) {
    if (bytes.length < _headerBytes) throw const FormatException('帧过短');
    final version = bytes[0] >> 4;
    final headerSize = (bytes[0] & 0x0F) * 4;
    final messageType = bytes[1] >> 4;
    final flags = bytes[1] & 0x0F;
    final compression = bytes[2] & 0x0F;
    if (version != 1 || headerSize < _headerBytes || headerSize > bytes.length) {
      throw const FormatException('帧头无效');
    }
    if (compression != 0 && compression != 1) {
      throw const FormatException('不支持压缩帧');
    }
    final view = ByteData.sublistView(bytes);
    var offset = headerSize;

    int readU32() {
      if (offset + 4 > bytes.length) throw const FormatException('帧长度越界');
      final value = view.getUint32(offset, Endian.big);
      offset += 4;
      return value;
    }

    int readI32() {
      if (offset + 4 > bytes.length) throw const FormatException('帧长度越界');
      final value = view.getInt32(offset, Endian.big);
      offset += 4;
      return value;
    }

    Uint8List slice(int length) {
      if (length < 0 || offset + length > bytes.length) {
        throw const FormatException('帧负载长度越界');
      }
      final value = Uint8List.sublistView(bytes, offset, offset + length);
      offset += length;
      return value;
    }

    String readString() {
      final length = readU32();
      if (length > bytes.length - offset) {
        throw const FormatException('帧字符串长度越界');
      }
      return utf8.decode(slice(length), allowMalformed: true);
    }

    int? sequence;
    final lowFlags = flags & 0x03;
    if (lowFlags == DoubaoMessageFlags.positiveSequence ||
        lowFlags == DoubaoMessageFlags.negativeSequence) {
      sequence = readI32();
    }
    int? event;
    String? sessionId;
    String? connectId;
    if (flags & DoubaoMessageFlags.withEvent != 0) {
      event = readI32();
      if (event >= DoubaoEventType.connectionStarted &&
          event <= DoubaoEventType.connectionFinished) {
        connectId = readString();
      } else if (event == DoubaoEventType.startConnection ||
          event == DoubaoEventType.finishConnection) {
        // 客户端连接事件没有 id 字段。
      } else {
        sessionId = readString();
      }
    }
    int? errorCode;
    if (messageType == DoubaoMessageType.error) {
      errorCode = readU32();
    }
    final payloadLength = readU32();
    if (payloadLength > bytes.length - offset) {
      throw const FormatException('帧负载长度越界');
    }
    var payload = slice(payloadLength);
    if (compression == 1 && payload.isNotEmpty) {
      try {
        payload = Uint8List.fromList(gzip.decode(payload));
      } on FormatException {
        throw const FormatException('帧解压失败');
      }
    }
    return DoubaoFrame(
      messageType: messageType,
      flags: flags,
      event: event,
      sessionId: sessionId,
      connectId: connectId,
      sequence: sequence,
      errorCode: errorCode,
      payload: payload,
    );
  }
}
