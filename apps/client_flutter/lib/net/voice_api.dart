/// 客户端语音 API（M08 客户端侧）。
///
/// 仅消费宿主已合并的语音路由：
/// * `GET Routes.aiVoiceProfile` 读取某 AI 的音色档案；
/// * `POST Routes.aiVoiceTicket` 签发 5 分钟短期会话票据（空 body）；
/// * `POST Routes.conversationAiVoice` 用本人 AI 的固定音色朗读一段文本。
///
/// 严格 DTO：字段集合受限、类型/范围校验、响应 `aiId` 必须等于请求值；
/// 未知字段（例如误配 `apiKey`/`vendorKey`）一律拒绝，客户端绝不摄入或回显
/// 任何厂商 key。朗读响应同样是有界、逐字节校验的音频信封。错误沿用
/// [HostConnection] 有界 401 续期，不新增重试；不含 UI、模型配置或厂商调用。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

bool _label(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.trim() == value &&
    !_control.hasMatch(value);

Map<String, Object?> _map(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw const FormatException();
  }
  return value.cast<String, Object?>();
}

/// 音色档案只读视图。字段与宿主 `VoiceProfile.toJson()` 对齐；不含厂商 key。
class VoiceProfileView {
  const VoiceProfileView._({
    required this.aiId,
    required this.provider,
    required this.model,
    required this.voiceId,
    required this.params,
    required this.revision,
    required this.consentRef,
    required this.activatedAt,
    this.pendingRevision,
    this.pendingParams,
  });

  final String aiId;
  final String provider;
  final String model;
  final String voiceId;
  final Map<String, Object?> params;
  final int revision;
  final String consentRef;
  final DateTime activatedAt;
  final int? pendingRevision;
  final Map<String, Object?>? pendingParams;

  factory VoiceProfileView.fromJson(
    Map<String, Object?> json, {
    required String expectedAiId,
  }) {
    try {
      const fields = {
        'aiId',
        'provider',
        'model',
        'voiceId',
        'params',
        'revision',
        'consentRef',
        'activatedAt',
        'pendingRevision',
        'pendingParams',
      };
      if (json.keys.any((key) => !fields.contains(key))) {
        throw const FormatException();
      }
      final aiId = json['aiId'];
      final revision = json['revision'];
      final activatedAt = json['activatedAt'];
      if (aiId is! String || aiId != expectedAiId) {
        throw const FormatException();
      }
      if (!_label(json['provider']) ||
          !_label(json['model']) ||
          !_label(json['voiceId']) ||
          !_label(json['consentRef'])) {
        throw const FormatException();
      }
      if (revision is! int || revision < 1) throw const FormatException();
      if (activatedAt is! String || DateTime.tryParse(activatedAt) == null) {
        throw const FormatException();
      }
      final params = _map(json['params']);
      final pendingRevision = json['pendingRevision'];
      final pendingParams = json['pendingParams'];
      if ((pendingRevision == null) != (pendingParams == null)) {
        throw const FormatException();
      }
      if (pendingRevision != null &&
          (pendingRevision is! int || pendingRevision < 1)) {
        throw const FormatException();
      }
      return VoiceProfileView._(
        aiId: aiId,
        provider: json['provider'] as String,
        model: json['model'] as String,
        voiceId: json['voiceId'] as String,
        params: params,
        revision: revision,
        consentRef: json['consentRef'] as String,
        activatedAt: DateTime.parse(activatedAt),
        pendingRevision: pendingRevision as int?,
        pendingParams: pendingParams == null ? null : _map(pendingParams),
      );
    } on FormatException {
      // Core ID/JSON parser errors may contain supplied source; keep it generic.
      throw const FormatException('音色档案响应无效');
    } on TypeError {
      throw const FormatException('音色档案响应无效');
    }
  }
}

/// 短期试听/合成会话票据视图。宿主只签发短期 opaque token，不含厂商 key。
class VoiceTicketView {
  const VoiceTicketView._({
    required this.token,
    required this.aiId,
    required this.expiresAt,
  });

  final String token;
  final String aiId;
  final DateTime expiresAt;

  factory VoiceTicketView.fromJson(
    Map<String, Object?> json, {
    required String expectedAiId,
  }) {
    try {
      const fields = {'token', 'aiId', 'expiresAt'};
      final token = json['token'];
      final aiId = json['aiId'];
      final expiresAt = json['expiresAt'];
      if (json.length != fields.length ||
          json.keys.any((key) => !fields.contains(key)) ||
          !_label(token) ||
          aiId is! String ||
          aiId != expectedAiId ||
          expiresAt is! String ||
          DateTime.tryParse(expiresAt) == null) {
        throw const FormatException();
      }
      return VoiceTicketView._(
        token: token as String,
        aiId: aiId,
        expiresAt: DateTime.parse(expiresAt),
      );
    } on FormatException {
      throw const FormatException('语音票据响应无效');
    } on TypeError {
      throw const FormatException('语音票据响应无效');
    }
  }
}

/// 一段由宿主代理合成的朗读音频（FR-30/31）。
///
/// 宿主按会话解析出已授权的 AI 音色档案，只回传有界字节；客户端不接触厂商
/// key，也不自行选择音色/参数。信封字段集合严格限定为宿主的五字段：
/// `{mime,size,sha256,dataBase64,durationMs}`，任何缺失、多余、类型/范围
/// 不符、摘要或 base64 不可回读、非 MP3/WAV 字节都视为不可信响应。
class VoiceSpeechView {
  const VoiceSpeechView._({
    required this.mime,
    required this.size,
    required this.sha256,
    required this.durationMs,
    required this.bytes,
  });

  /// 单段朗读音频上限 2 MiB；与宿主路由的上限一致。
  static const int maxBytes = 2 * 1024 * 1024;

  static const String mimeMpeg = 'audio/mpeg';
  static const String mimeWav = 'audio/wav';

  /// 宿主五字段 JSON 信封的响应字节上限：base64 按 4/3 估算并留出信封余量。
  static const int maxResponseBytes = ((maxBytes + 2) ~/ 3) * 4 + 1024;

  final String mime;
  final int size;
  final String sha256;

  /// 宿主声明的音频时长（毫秒），可能为 0；仅用于展示，不参与播放控制。
  final int durationMs;
  final Uint8List bytes;

  factory VoiceSpeechView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('语音朗读响应无效');
    try {
      const fields = {'mime', 'size', 'sha256', 'dataBase64', 'durationMs'};
      final mime = json['mime'];
      final size = json['size'];
      final digest = json['sha256'];
      final encoded = json['dataBase64'];
      final durationMs = json['durationMs'];
      if (json.length != fields.length ||
          !json.keys.every((key) => fields.contains(key)) ||
          (mime != mimeMpeg && mime != mimeWav) ||
          size is! int ||
          size < 1 ||
          size > maxBytes ||
          digest is! String ||
          !_sha256Hex.hasMatch(digest) ||
          encoded is! String ||
          encoded.length != ((size + 2) ~/ 3) * 4 ||
          durationMs is! int ||
          durationMs < 0) {
        throw invalid;
      }
      final Uint8List bytes;
      try {
        bytes = base64Decode(encoded);
      } on FormatException {
        throw invalid;
      }
      if (bytes.length != size ||
          base64Encode(bytes) != encoded ||
          _digest(bytes) != digest ||
          !_hasAudioMagic(bytes)) {
        throw invalid;
      }
      return VoiceSpeechView._(
        mime: mime as String,
        size: size,
        sha256: digest,
        durationMs: durationMs,
        bytes: bytes.asUnmodifiableView(),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }

  static String _digest(Uint8List bytes) =>
      crypto.sha256.convert(bytes).toString();

  // Coarse container sniffing only: this is not a second audio parser and says
  // nothing about codec support. MP3 may start with an ID3 tag or a frame sync
  // (0xFF plus the three high bits set); WAV is a RIFF/WAVE container.
  static bool _hasAudioMagic(Uint8List bytes) {
    if (bytes.length >= 12 &&
        _matches(bytes, 0, const [0x52, 0x49, 0x46, 0x46]) && // RIFF
        _matches(bytes, 8, const [0x57, 0x41, 0x56, 0x45])) {
      // WAVE
      return true;
    }
    if (bytes.length >= 3 && _matches(bytes, 0, const [0x49, 0x44, 0x33])) {
      // ID3
      return true;
    }
    return bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0;
  }

  static bool _matches(Uint8List bytes, int offset, List<int> expected) {
    for (var index = 0; index < expected.length; index++) {
      if (bytes[offset + index] != expected[index]) return false;
    }
    return true;
  }
}

/// 宿主本机语音厂商配置状态（不含任何厂商密钥）。
///
/// 宿主只回传固定标签与布尔值；客户端据此诚实地隐藏未配置时的朗读入口，
/// 而不是先给一个必然失败的按钮。
class VoiceVendorStatusView {
  const VoiceVendorStatusView._({
    required this.provider,
    required this.ttsConfigured,
    required this.asrConfigured,
    required this.defaultSpeakerConfigured,
  });

  final String provider;
  final bool ttsConfigured;
  final bool asrConfigured;
  final bool defaultSpeakerConfigured;

  /// 私聊朗读需要 TTS 与本机默认音色档案都已配置。
  bool get assistantVoiceReady => ttsConfigured && defaultSpeakerConfigured;

  factory VoiceVendorStatusView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('语音配置响应无效');
    try {
      const fields = {
        'provider',
        'ttsConfigured',
        'asrConfigured',
        'defaultSpeakerConfigured',
      };
      final provider = json['provider'];
      if (json.length != fields.length ||
          !json.keys.every((key) => fields.contains(key)) ||
          !_label(provider) ||
          json['ttsConfigured'] is! bool ||
          json['asrConfigured'] is! bool ||
          json['defaultSpeakerConfigured'] is! bool) {
        throw invalid;
      }
      return VoiceVendorStatusView._(
        provider: provider as String,
        ttsConfigured: json['ttsConfigured'] as bool,
        asrConfigured: json['asrConfigured'] as bool,
        defaultSpeakerConfigured: json['defaultSpeakerConfigured'] as bool,
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 宿主语音适配器：读取档案、签发票据、请求一段有界朗读音频；不做 UI/模型
/// 配置/厂商调用。
class VoiceApi {
  VoiceApi(this.connection);
  final HostConnection connection;

  /// 单条消息可朗读文本的字符上限（宿主按同一上限接受）。
  static const int maxSpeechCharacters = 500;

  Future<VoiceProfileView> readProfile(
    String aiId, {
    bool retryAuthentication = true,
  }) async {
    final response = await _request(
      'GET',
      aiId,
      retryAuthentication: retryAuthentication,
    );
    return VoiceProfileView.fromJson(response, expectedAiId: aiId);
  }

  Future<VoiceTicketView> issueTicket(
    String aiId, {
    bool retryAuthentication = true,
  }) async {
    final response = await _request(
      'POST',
      aiId,
      retryAuthentication: retryAuthentication,
    );
    return VoiceTicketView.fromJson(response, expectedAiId: aiId);
  }

  /// 读取本机语音厂商配置状态（有界 GET，不含密钥）。只用于诚实地隐藏未
  /// 配置时的朗读入口；配置内容本身仍由宿主与厂商侧决定。
  Future<VoiceVendorStatusView> readVendorStatus({
    HostReadCancellation? cancellation,
  }) async {
    try {
      final payload = await connection.getBoundedJson(
        Routes.voiceVendorStatus,
        maxResponseBytes: 1024,
        cancellation: cancellation,
      );
      return VoiceVendorStatusView.fromJson(payload);
    } on FormatException {
      throw const FormatException('语音配置响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// 用当前会话里该 AI 的固定音色朗读一段文本，返回宿主合成的有界音频。
  ///
  /// 一次调用最多合成 500 个字符、不允许控制字符（宿主按同一规则校验）。
  /// 只发一个有界 POST；合成是计费且非幂等的操作：除显式 401（宿主在合成
  /// 前就拒绝了请求）外，任何失败都不重放——连接中断后的结果未知，重试可能
  /// 重复合成。`retryAuthentication` 为真时允许 401 后重放一次有界请求；调用
  /// 方自带取消句柄时不做该重放。
  Future<VoiceSpeechView> speakForConversation(
    String conversationId, {
    required String text,
    bool retryAuthentication = true,
    HostReadCancellation? cancellation,
  }) async {
    final String id;
    try {
      id = ConversationId.parse(conversationId).value;
    } on FormatException {
      throw const FormatException('语音朗读参数无效');
    }
    if (text.trim().isEmpty ||
        text.length > maxSpeechCharacters ||
        _control.hasMatch(text)) {
      throw const FormatException('语音朗读参数无效');
    }
    final path = Routes.conversationAiVoice.replaceFirst(
      '{conversationId}',
      Uri.encodeComponent(id),
    );
    try {
      return await _readSpeech(path, text, cancellation);
    } on HostRequestException catch (error) {
      if (!retryAuthentication ||
          cancellation != null ||
          error.failure.code != FailureCode.unauthenticated ||
          error.failure.details['authenticationRenewalFailed'] == true) {
        rethrow;
      }
      // 显式 401 说明宿主没有开始合成；重放一次不会重复计费。
      return _readSpeech(path, text, null);
    }
  }

  /// 一次有界朗读请求。响应过大、JSON 解码失败或 DTO 不符统一归为
  /// [VoiceSpeechView] 的不可信响应，绝不把宿主正文片段带进异常信息。
  Future<VoiceSpeechView> _readSpeech(
    String path,
    String text,
    HostReadCancellation? cancellation,
  ) async {
    try {
      final payload = await connection.requestBoundedObject(
        'POST',
        path,
        body: {'text': text},
        maxResponseBytes: VoiceSpeechView.maxResponseBytes,
        expectedStatus: 200,
        cancellation: cancellation,
      );
      return VoiceSpeechView.fromJson(payload);
    } on FormatException {
      throw const FormatException('语音朗读响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  Future<Map<String, Object?>> _request(
    String method,
    String aiId, {
    required bool retryAuthentication,
  }) async {
    try {
      AiId.parse(aiId);
    } on FormatException {
      throw const FormatException('语音档案参数无效');
    }
    final template = method == 'GET'
        ? Routes.aiVoiceProfile
        : Routes.aiVoiceTicket;
    final path = template.replaceFirst('{aiId}', Uri.encodeComponent(aiId));
    try {
      return await connection.request(
        method,
        path,
        retryAuthentication: retryAuthentication,
      );
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}
