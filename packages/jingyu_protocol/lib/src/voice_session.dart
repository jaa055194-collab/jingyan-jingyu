/// M08 阶段七：通话与群语音房的实时会话帧（WebSocket）。
///
/// 传输约定：
/// * 文本帧是 UTF-8 JSON 控制帧，信封固定为
///   `{"v":1,"type":"...","id":"...","at":"UTC ISO8601","payload":{...}}`；
/// * 二进制帧只作为紧邻控制帧的数据体（上行一句 WAV、一张脱敏帧图；
///   下行一句合成音频、一段房内转发音频）；
/// * 解析失败一律返回 [Err]，绝不返回“尽力而为”的半成品。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

/// 实时会话协议版本；破坏性变更必须抬版本。
const int voiceSessionProtocolVersion = 1;

/// 单条控制帧上限（UTF-8 字节）。
const int maxVoiceControlFrameBytes = 32 * 1024;

/// 单句语音上限（与宿主既有 ASR/语音附件契约一致）。
const int maxVoiceUtteranceBytes = 2 * 1024 * 1024;

/// 单句语音时长上限。
const Duration maxVoiceUtteranceDuration = Duration(seconds: 60);

/// 单张脱敏帧图上限。
const int maxVoiceImageBytes = 1 * 1024 * 1024;

/// 帧图长边上限（客户端重编码后必须满足）。
const int maxVoiceImageEdge = 1280;

/// 转写/字幕文本上限（字符）。
const int maxVoiceTranscriptChars = 2000;

/// 客户端 → 宿主的控制帧类型。
abstract final class VoiceClientFrameType {
  static const String callAnswer = 'call.answer';
  static const String callEnd = 'call.end';
  static const String callInterrupt = 'call.interrupt';
  static const String callUtterance = 'call.utterance';
  static const String callVision = 'call.vision';
  static const String roomJoin = 'room.join';
  static const String roomLeave = 'room.leave';
  static const String roomSpeak = 'room.speak';
  static const String roomAiPrompt = 'room.ai.prompt';
  static const String ping = 'ping';

  static const Set<String> all = {
    callAnswer,
    callEnd,
    callInterrupt,
    callUtterance,
    callVision,
    roomJoin,
    roomLeave,
    roomSpeak,
    roomAiPrompt,
    ping,
  };

  /// 该控制帧之后必须紧跟一个二进制数据体的类型集合。
  static const Set<String> carriesBinary = {
    callUtterance,
    callVision,
    roomSpeak,
  };
}

/// 宿主 → 客户端的控制帧类型。
abstract final class VoiceHostFrameType {
  static const String ready = 'ready';
  static const String state = 'state';
  static const String transcript = 'transcript';
  static const String speech = 'speech';
  static const String interrupted = 'interrupted';
  static const String vision = 'vision';
  static const String summary = 'summary';
  static const String participants = 'participants';
  static const String roomSpeech = 'room.speech';
  static const String error = 'error';
  static const String pong = 'pong';

  static const Set<String> all = {
    ready,
    state,
    transcript,
    speech,
    interrupted,
    vision,
    summary,
    participants,
    roomSpeech,
    error,
    pong,
  };

  /// 该控制帧之后宿主会紧跟一个二进制音频帧。
  static const Set<String> carriesBinary = {speech, roomSpeech};
}

/// 一条已解析的控制帧。
class VoiceControlFrame {
  const VoiceControlFrame({
    required this.type,
    required this.id,
    required this.at,
    required this.payload,
  });

  final String type;
  final String id;
  final DateTime at;
  final Map<String, Object?> payload;

  Map<String, Object?> toEnvelope() => {
    'v': voiceSessionProtocolVersion,
    'type': type,
    'id': id,
    'at': at.toUtc().toIso8601String(),
    'payload': payload,
  };

  String encode() => jsonEncode(toEnvelope());
}

/// 严格的 id 校验：1–64 个非控制字符。
final RegExp _frameId = RegExp(r'^[A-Za-z0-9_.:\-]{1,64}$');

/// 编码一条控制帧。
///
/// [id] 缺省用时间戳生成；调用方通常显式传入以关联回执。
String encodeVoiceControlFrame({
  required String type,
  required Map<String, Object?> payload,
  String? id,
  DateTime? at,
}) {
  final stamp = at ?? DateTime.now().toUtc();
  final frameId = id ?? 'f${stamp.microsecondsSinceEpoch}';
  return jsonEncode({
    'v': voiceSessionProtocolVersion,
    'type': type,
    'id': frameId,
    'at': stamp.toUtc().toIso8601String(),
    'payload': payload,
  });
}

/// 解析一条客户端/宿主控制帧。
///
/// 严格校验：版本、类型白名单、id、时间、payload 必须是 JSON 对象；
/// 上限以 UTF-8 字节计。失败返回 `invalidArgument`。
Result<VoiceControlFrame> decodeVoiceControlFrame(
  Object? raw, {
  required Set<String> allowedTypes,
}) {
  String? text;
  if (raw is String) {
    text = raw;
  } else if (raw is List<int>) {
    if (raw.length > maxVoiceControlFrameBytes) {
      return err(FailureCode.invalidArgument, '控制帧过大');
    }
    try {
      text = utf8.decode(raw);
    } on FormatException {
      return err(FailureCode.invalidArgument, '控制帧不是 UTF-8');
    }
  } else {
    return err(FailureCode.invalidArgument, '控制帧必须是文本');
  }
  if (text.isEmpty || utf8.encode(text).length > maxVoiceControlFrameBytes) {
    return err(FailureCode.invalidArgument, '控制帧过大');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return err(FailureCode.invalidArgument, '控制帧不是 JSON');
  }
  if (decoded is! Map) return err(FailureCode.invalidArgument, '控制帧信封必须是对象');
  final version = decoded['v'];
  if (version != voiceSessionProtocolVersion) {
    return err(FailureCode.invalidArgument, '协议版本不支持');
  }
  final type = decoded['type'];
  if (type is! String || !allowedTypes.contains(type)) {
    return err(FailureCode.invalidArgument, '未知帧类型');
  }
  final id = decoded['id'];
  if (id is! String || !_frameId.hasMatch(id)) {
    return err(FailureCode.invalidArgument, '帧 id 非法');
  }
  final atRaw = decoded['at'];
  final at = atRaw is String ? DateTime.tryParse(atRaw) : null;
  if (at == null) return err(FailureCode.invalidArgument, '帧时间非法');
  final payload = decoded['payload'];
  if (payload is! Map) return err(FailureCode.invalidArgument, 'payload 必须是对象');
  final typed = <String, Object?>{};
  for (final entry in payload.entries) {
    final key = entry.key;
    if (key is! String) return err(FailureCode.invalidArgument, 'payload 键必须是字符串');
    typed[key] = entry.value;
  }
  return Ok(
    VoiceControlFrame(
      type: type,
      id: id,
      at: at.toUtc(),
      payload: Map<String, Object?>.unmodifiable(typed),
    ),
  );
}

/// 上行语音数据体的 MIME 白名单（宿主复用既有 WAV/PCM 契约）。
const Set<String> voiceUtteranceMimeTypes = {
  'audio/wav',
  'audio/x-wav',
  'audio/wave',
  'audio/pcm',
  'audio/L16',
  'audio/raw',
};

/// 上行帧图 MIME 白名单（客户端重编码后只允许这两种）。
const Set<String> voiceVisionMimeTypes = {'image/jpeg', 'image/png'};
