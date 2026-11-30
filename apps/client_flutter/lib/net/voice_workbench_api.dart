/// 客户端音色工作台 API（FR-31，阶段七 §3.4）。
///
/// 只消费宿主已合并的工作台路由：档案创建/读取、revision 历史、参数 stage 与
/// 句边界 apply、回滚、同意记录、样本质检元数据登记、A/B 预览、删除、厂商音色
/// 目录（诚实 unavailable）。
///
/// 约定：
/// * 严格 DTO：字段集合受限、类型/范围校验；档案响应 `aiId` 必须等于请求值；
///   未知字段（例如误配 `apiKey`/`vendorKey`）一律拒绝，客户端绝不摄入厂商 key。
/// * 写请求用 [HostConnection.requestBoundedObject]：有界、不重试、不自动续期；
///   合成预览属于计费操作，除显式失败外不重放。
/// * 预览只返回有界字节（≤2 MiB）与摘要，播放由调用方注入的回调决定，本文件
///   不自动播放、不落盘。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'voice_api.dart';

final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

bool _label(Object? value, {int max = 200}) =>
    value is String &&
    value.isNotEmpty &&
    value.trim() == value &&
    value.length <= max &&
    !_control.hasMatch(value);

Map<String, Object?> _map(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw const FormatException();
  }
  return value.cast<String, Object?>();
}

/// 工作台参数与文本的客户端侧上限（与宿主 §3.4 白名单一致）。
abstract final class VoiceWorkbenchLimits {
  /// 语速。
  static const double minSpeed = 0.5;
  static const double maxSpeed = 2.0;

  /// 音调（半音）。
  static const double minPitch = -12;
  static const double maxPitch = 12;

  /// 音量。
  static const double minVolume = 0;
  static const double maxVolume = 2;

  /// instruction/emotion 最大字符数。
  static const int maxStyleChars = 200;

  /// 预览文本最大字符数。
  static const int maxPreviewChars = 500;

  /// 单段预览音频上限。
  static const int maxPreviewBytes = 2 * 1024 * 1024;

  /// 预览响应字节上限：base64 按 4/3 估算并留出信封余量。
  static const int maxPreviewResponseBytes =
      ((maxPreviewBytes + 2) ~/ 3) * 4 + 1024;

  /// 允许绑定的参数键。
  static const Set<String> paramKeys = <String>{
    'speed',
    'pitch',
    'volume',
    'instruction',
    'emotion',
  };
}

/// 一次历史 revision 快照。
class VoiceRevisionView {
  const VoiceRevisionView._({
    required this.revision,
    required this.params,
    required this.createdAt,
  });

  final int revision;
  final Map<String, Object?> params;
  final DateTime createdAt;

  factory VoiceRevisionView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('音色 revision 响应无效');
    try {
      const fields = {'revision', 'params', 'createdAt'};
      if (json.length != fields.length ||
          json.keys.any((key) => !fields.contains(key))) {
        throw invalid;
      }
      final revision = json['revision'];
      final createdAt = json['createdAt'];
      if (revision is! int ||
          revision < 1 ||
          createdAt is! String ||
          DateTime.tryParse(createdAt) == null) {
        throw invalid;
      }
      return VoiceRevisionView._(
        revision: revision,
        params: _map(json['params']),
        createdAt: DateTime.parse(createdAt),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 同意声明记录；删除档案后仍可由宿主读取。
class VoiceConsentView {
  const VoiceConsentView._({
    required this.consentRef,
    required this.aiId,
    required this.grantedBy,
    required this.grantedAt,
    required this.scope,
  });

  final String consentRef;
  final String aiId;
  final String grantedBy;
  final DateTime grantedAt;
  final String scope;

  factory VoiceConsentView.fromJson(
    Map<String, Object?> json, {
    required String expectedAiId,
  }) {
    const invalid = FormatException('同意记录响应无效');
    try {
      const fields = {'consentRef', 'aiId', 'grantedBy', 'grantedAt', 'scope'};
      if (json.length != fields.length ||
          json.keys.any((key) => !fields.contains(key))) {
        throw invalid;
      }
      final consentRef = json['consentRef'];
      final aiId = json['aiId'];
      final grantedBy = json['grantedBy'];
      final grantedAt = json['grantedAt'];
      final scope = json['scope'];
      if (!_label(consentRef) ||
          aiId is! String ||
          aiId != expectedAiId ||
          !_label(grantedBy) ||
          grantedAt is! String ||
          DateTime.tryParse(grantedAt) == null ||
          scope is! String ||
          scope.trim().isEmpty ||
          _control.hasMatch(scope)) {
        throw invalid;
      }
      return VoiceConsentView._(
        consentRef: consentRef as String,
        aiId: aiId,
        grantedBy: grantedBy as String,
        grantedAt: DateTime.parse(grantedAt),
        scope: scope,
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 一次 A/B 预览结果：有界音频字节 + 摘要 + 实际使用的 revision。
///
/// 与既有朗读信封同构，另加宿主声明的 `revision`（current 或 pendingRevision）。
class VoicePreviewView {
  const VoicePreviewView._({
    required this.mime,
    required this.size,
    required this.sha256,
    required this.revision,
    required this.durationMs,
    required this.bytes,
  });

  static const String mimeMpeg = 'audio/mpeg';
  static const String mimeWav = 'audio/wav';

  final String mime;
  final int size;
  final String sha256;
  final int revision;
  final int durationMs;
  final Uint8List bytes;

  factory VoicePreviewView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('音色预览响应无效');
    try {
      const fields = {
        'mime',
        'size',
        'sha256',
        'dataBase64',
        'durationMs',
        'revision',
      };
      final mime = json['mime'];
      final size = json['size'];
      final digest = json['sha256'];
      final encoded = json['dataBase64'];
      final durationMs = json['durationMs'];
      final revision = json['revision'];
      if (json.length != fields.length ||
          !json.keys.every((key) => fields.contains(key)) ||
          (mime != mimeMpeg && mime != mimeWav) ||
          size is! int ||
          size < 1 ||
          size > VoiceWorkbenchLimits.maxPreviewBytes ||
          digest is! String ||
          !_sha256Hex.hasMatch(digest) ||
          encoded is! String ||
          encoded.length != ((size + 2) ~/ 3) * 4 ||
          durationMs is! int ||
          durationMs < 0 ||
          revision is! int ||
          revision < 1) {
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
          crypto.sha256.convert(bytes).toString() != digest ||
          !_hasAudioMagic(bytes)) {
        throw invalid;
      }
      return VoicePreviewView._(
        mime: mime as String,
        size: size,
        sha256: digest,
        revision: revision,
        durationMs: durationMs,
        bytes: bytes.asUnmodifiableView(),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }

  /// 播放回调使用的不可变字节。
  List<int> get playableBytes => bytes;

  // 仅做容器级粗检（与 host/voice_api.dart 一致）：ID3/MPEG 帧同步/RIFF WAVE。
  static bool _hasAudioMagic(Uint8List bytes) {
    if (bytes.length >= 12 &&
        _matches(bytes, 0, const [0x52, 0x49, 0x46, 0x46]) &&
        _matches(bytes, 8, const [0x57, 0x41, 0x56, 0x45])) {
      return true;
    }
    if (bytes.length >= 3 && _matches(bytes, 0, const [0x49, 0x44, 0x33])) {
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

/// 本机可绑定的一个音色条目。
class VoiceAccountVoiceView {
  const VoiceAccountVoiceView._({
    required this.provider,
    required this.model,
    required this.voiceId,
    required this.source,
  });

  final String provider;
  final String model;
  final String voiceId;

  /// `local-default` 表示来自本机显式配置，而非厂商目录。
  final String source;

  factory VoiceAccountVoiceView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('音色目录响应无效');
    try {
      const fields = {'provider', 'model', 'voiceId', 'source'};
      final provider = json['provider'];
      final model = json['model'];
      final voiceId = json['voiceId'];
      final source = json['source'];
      if (json.keys.any((key) => !fields.contains(key)) ||
          !_label(provider) ||
          !_label(model) ||
          !_label(voiceId) ||
          !_label(source, max: 40)) {
        throw invalid;
      }
      return VoiceAccountVoiceView._(
        provider: provider as String,
        model: model as String,
        voiceId: voiceId as String,
        source: source as String,
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 厂商音色目录状态：目录不可用时诚实标注，不伪造列表。
class VoiceAccountVoicesView {
  const VoiceAccountVoicesView._({
    required this.provider,
    required this.available,
    required this.reason,
    required this.voices,
  });

  final String provider;
  final bool available;

  /// 不可用原因（宿主固定标签，例如 `vendor_list_unavailable`）。
  final String? reason;
  final List<VoiceAccountVoiceView> voices;

  factory VoiceAccountVoicesView.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('音色目录响应无效');
    try {
      const fields = {'provider', 'available', 'reason', 'voices'};
      final provider = json['provider'];
      final available = json['available'];
      final reason = json['reason'];
      final rawVoices = json['voices'];
      if (json.length != fields.length ||
          json.keys.any((key) => !fields.contains(key)) ||
          !_label(provider) ||
          available is! bool ||
          (reason != null && !_label(reason, max: 100)) ||
          rawVoices is! List) {
        throw invalid;
      }
      if (json['reason'] == null && !available) throw invalid;
      final voices = <VoiceAccountVoiceView>[];
      for (final item in rawVoices) {
        if (item is! Map) throw invalid;
        voices.add(
          VoiceAccountVoiceView.fromJson(item.cast<String, Object?>()),
        );
      }
      return VoiceAccountVoicesView._(
        provider: provider as String,
        available: available,
        reason: reason as String?,
        voices: List<VoiceAccountVoiceView>.unmodifiable(voices),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 样本导入的质检元数据（不含音频字节，客户端不保存音频）。
class VoiceSampleInput {
  const VoiceSampleInput({
    required this.durationSeconds,
    required this.sampleRateHz,
    required this.channels,
    required this.consentRef,
    this.hasBgm = false,
    this.hasReverb = false,
    this.silenceRatio = 0,
    this.clippingRatio = 0,
    this.snrDb = 30,
    this.multiVoice = false,
  });

  final double durationSeconds;
  final int sampleRateHz;
  final int channels;
  final String consentRef;
  final bool hasBgm;
  final bool hasReverb;
  final double silenceRatio;
  final double clippingRatio;
  final double snrDb;
  final bool multiVoice;

  /// 与宿主门槛一致的本地预检；返回 null 表示通过。
  String? validate() {
    if (!_label(consentRef)) return '必须填写同意声明引用';
    if (!durationSeconds.isFinite ||
        durationSeconds < 10 ||
        durationSeconds > 30) {
      return '样本时长必须在 10–30s';
    }
    if (channels != 1) return '样本必须单声道';
    if (sampleRateHz < 16000) return '采样率必须 ≥16kHz';
    if (hasBgm || hasReverb) return '样本不能含 BGM 或混响';
    if (multiVoice) return '样本不能含多人声';
    if (silenceRatio > 0.5) return '静音比例过高';
    if (clippingRatio > 0.01) return '削波比例过高';
    if (snrDb < 15) return '信噪比过低';
    return null;
  }

  Map<String, Object?> toJson() => {
    'durationSeconds': durationSeconds,
    'sampleRateHz': sampleRateHz,
    'channels': channels,
    'hasBgm': hasBgm,
    'hasReverb': hasReverb,
    'silenceRatio': silenceRatio,
    'clippingRatio': clippingRatio,
    'snrDb': snrDb,
    'multiVoice': multiVoice,
    'consentRef': consentRef,
  };
}

/// 删除档案的结果：同意记录仍然保留。
class VoiceWorkbenchDeleteResult {
  const VoiceWorkbenchDeleteResult._({
    required this.deleted,
    required this.consents,
  });

  final bool deleted;
  final List<VoiceConsentView> consents;

  factory VoiceWorkbenchDeleteResult.fromJson(
    Map<String, Object?> json, {
    required String expectedAiId,
  }) {
    const invalid = FormatException('删除音色档案响应无效');
    try {
      const fields = {'deleted', 'consents'};
      final deleted = json['deleted'];
      final rawConsents = json['consents'];
      if (json.length != fields.length ||
          !json.keys.every((key) => fields.contains(key)) ||
          deleted is! bool ||
          !deleted ||
          rawConsents is! List) {
        throw invalid;
      }
      return VoiceWorkbenchDeleteResult._(
        deleted: deleted,
        consents: List<VoiceConsentView>.unmodifiable([
          for (final item in rawConsents)
            if (item is Map)
              VoiceConsentView.fromJson(
                item.cast<String, Object?>(),
                expectedAiId: expectedAiId,
              )
            else
              throw invalid,
        ]),
      );
    } on FormatException {
      throw invalid;
    } on TypeError {
      throw invalid;
    }
  }
}

/// 工作台 API 的最小接口：页面只依赖它，测试可注入 fake（绝不发真实请求、
/// 绝不播放声音）。
abstract interface class VoiceWorkbenchApiContract {
  Future<VoiceProfileView> readProfile(String aiId);

  Future<VoiceProfileView> createProfile(
    String aiId, {
    required String provider,
    required String model,
    required String voiceId,
    required String consentRef,
    required String grantedBy,
    Map<String, Object?> params,
  });

  Future<List<VoiceRevisionView>> readHistory(String aiId);

  Future<VoiceProfileView> stageParams(
    String aiId,
    Map<String, Object?> params,
  );

  Future<VoiceProfileView> applyParams(String aiId);

  Future<VoiceProfileView> rollback(String aiId, int revision);

  Future<List<VoiceConsentView>> readConsents(String aiId);

  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId);

  Future<String> importSample(String aiId, VoiceSampleInput sample);

  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending,
  });

  Future<VoiceAccountVoicesView> readAccountVoices();
}

/// 宿主音色工作台适配器；不含 UI、不播放、不落盘。
class VoiceWorkbenchApi implements VoiceWorkbenchApiContract {
  VoiceWorkbenchApi(this.connection);

  final HostConnection connection;

  static const int _maxProfileBytes = 16 * 1024;
  static const int _maxHistoryBytes = 64 * 1024;
  static const int _maxConsentsBytes = 64 * 1024;
  static const int _maxVoicesBytes = 16 * 1024;
  static const int _maxSampleBytes = 4 * 1024;
  static const int _maxDeleteBytes = 64 * 1024;

  /// 读取档案（与既有 [VoiceApi.readProfile] 同一路由与 DTO）。
  @override
  Future<VoiceProfileView> readProfile(String aiId) async {
    final payload = await _get(
      Routes.aiVoiceProfile,
      aiId,
      maxResponseBytes: _maxProfileBytes,
    );
    return _profile(payload, aiId);
  }

  /// 创建工作台档案并立即激活；重复创建由宿主返回 conflict。
  @override
  Future<VoiceProfileView> createProfile(
    String aiId, {
    required String provider,
    required String model,
    required String voiceId,
    required String consentRef,
    required String grantedBy,
    Map<String, Object?> params = const <String, Object?>{},
  }) async {
    final validated = _validateParams(params, allowEmpty: true);
    if (!_label(provider) ||
        !_label(model) ||
        !_label(voiceId) ||
        !_label(consentRef) ||
        !_label(grantedBy)) {
      throw const FormatException('音色档案参数无效');
    }
    final payload = await _write(
      Routes.aiVoiceProfile,
      aiId,
      body: {
        'provider': provider,
        'model': model,
        'voiceId': voiceId,
        'consentRef': consentRef,
        'grantedBy': grantedBy,
        if (validated.isNotEmpty) 'params': validated,
      },
      maxResponseBytes: _maxProfileBytes,
    );
    return _profile(payload, aiId);
  }

  /// revision 历史（只含 params/createdAt，无音频）。
  @override
  Future<List<VoiceRevisionView>> readHistory(String aiId) async {
    final payload = await _get(
      Routes.aiVoiceProfileHistory,
      aiId,
      maxResponseBytes: _maxHistoryBytes,
    );
    try {
      if (payload.length != 1 || payload['revisions'] is! List) {
        throw const FormatException();
      }
      return List<VoiceRevisionView>.unmodifiable([
        for (final item in payload['revisions']! as List)
          if (item is Map)
            VoiceRevisionView.fromJson(item.cast<String, Object?>())
          else
            throw const FormatException(),
      ]);
    } on FormatException {
      throw const FormatException('音色 revision 响应无效');
    } on TypeError {
      throw const FormatException('音色 revision 响应无效');
    }
  }

  /// 登记待生效参数：句边界 apply 前不改变当前 revision。
  @override
  Future<VoiceProfileView> stageParams(
    String aiId,
    Map<String, Object?> params,
  ) async {
    final validated = _validateParams(params);
    final payload = await _write(
      Routes.aiVoiceProfileParams,
      aiId,
      body: {'params': validated},
      maxResponseBytes: _maxProfileBytes,
    );
    return _profile(payload, aiId);
  }

  /// 句边界：把待生效参数提升为当前 revision。
  @override
  Future<VoiceProfileView> applyParams(String aiId) async {
    final payload = await _write(
      Routes.aiVoiceProfileApply,
      aiId,
      maxResponseBytes: _maxProfileBytes,
    );
    return _profile(payload, aiId);
  }

  /// 回滚到历史 revision（仍待 apply 才在句边界生效）。
  @override
  Future<VoiceProfileView> rollback(String aiId, int revision) async {
    if (revision < 1 || revision > 0x7fffffff) {
      throw const FormatException('回滚 revision 参数无效');
    }
    final payload = await _write(
      Routes.aiVoiceProfileRollback,
      aiId,
      body: {'revision': revision},
      maxResponseBytes: _maxProfileBytes,
    );
    return _profile(payload, aiId);
  }

  /// 同意声明记录；删除档案后仍可读取。
  @override
  Future<List<VoiceConsentView>> readConsents(String aiId) async {
    final payload = await _get(
      Routes.aiVoiceProfileConsents,
      aiId,
      maxResponseBytes: _maxConsentsBytes,
    );
    return _consents(payload, aiId);
  }

  /// 删除档案与音频引用，保留同意记录。
  @override
  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId) async {
    final payload = await _delete(
      Routes.aiVoiceProfile,
      aiId,
      maxResponseBytes: _maxDeleteBytes,
    );
    return VoiceWorkbenchDeleteResult.fromJson(payload, expectedAiId: aiId);
  }

  /// 登记样本质检元数据；不保存音频字节。返回宿主样本引用。
  @override
  Future<String> importSample(String aiId, VoiceSampleInput sample) async {
    final invalid = sample.validate();
    if (invalid != null) throw FormatException(invalid);
    final payload = await _write(
      Routes.aiVoiceProfileSamples,
      aiId,
      body: sample.toJson(),
      maxResponseBytes: _maxSampleBytes,
    );
    try {
      final sampleId = payload['sampleId'];
      if (payload.length != 1 || !_label(sampleId)) {
        throw const FormatException();
      }
      return sampleId as String;
    } on FormatException {
      throw const FormatException('样本登记响应无效');
    } on TypeError {
      throw const FormatException('样本登记响应无效');
    }
  }

  /// A/B 预览：用当前 revision 或待生效参数合成一段文本。
  ///
  /// 只发一次有界请求；失败不重放（合成可能已计费）。返回字节仅供调用方
  /// 通过注入的播放回调处理，本 API 不自动播放。
  @override
  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending = false,
  }) async {
    if (text.trim().isEmpty ||
        text.length > VoiceWorkbenchLimits.maxPreviewChars ||
        _control.hasMatch(text)) {
      throw const FormatException('预览文本必须为 1–500 字且不含控制字符');
    }
    final payload = await _write(
      Routes.aiVoiceProfilePreview,
      aiId,
      body: {'text': text, 'revision': pending ? 'pending' : 'current'},
      maxResponseBytes: VoiceWorkbenchLimits.maxPreviewResponseBytes,
    );
    return VoicePreviewView.fromJson(payload);
  }

  /// 当前账号可绑定的音色目录；厂商目录不可用时诚实返回 unavailable。
  @override
  Future<VoiceAccountVoicesView> readAccountVoices() async {
    try {
      final payload = await connection.getBoundedJson(
        Routes.voiceAccountVoices,
        maxResponseBytes: _maxVoicesBytes,
      );
      return VoiceAccountVoicesView.fromJson(payload);
    } on FormatException {
      throw const FormatException('音色目录响应无效');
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

  // ---- 内部 ----

  VoiceProfileView _profile(Map<String, Object?> payload, String aiId) {
    try {
      return VoiceProfileView.fromJson(payload, expectedAiId: aiId);
    } on FormatException {
      throw const FormatException('音色工作台响应无效');
    }
  }

  List<VoiceConsentView> _consents(Map<String, Object?> payload, String aiId) {
    try {
      if (payload.length != 1 || payload['consents'] is! List) {
        throw const FormatException();
      }
      return List<VoiceConsentView>.unmodifiable([
        for (final item in payload['consents']! as List)
          if (item is Map)
            VoiceConsentView.fromJson(
              item.cast<String, Object?>(),
              expectedAiId: aiId,
            )
          else
            throw const FormatException(),
      ]);
    } on FormatException {
      throw const FormatException('同意记录响应无效');
    } on TypeError {
      throw const FormatException('同意记录响应无效');
    }
  }

  Map<String, Object?> _validateParams(
    Map<String, Object?> params, {
    bool allowEmpty = false,
  }) {
    final validated = <String, Object?>{};
    for (final entry in params.entries) {
      final key = entry.key;
      if (!VoiceWorkbenchLimits.paramKeys.contains(key)) {
        throw const FormatException('存在不支持的音色参数');
      }
      final value = entry.value;
      switch (key) {
        case 'speed':
          validated[key] = _range(
            value,
            VoiceWorkbenchLimits.minSpeed,
            VoiceWorkbenchLimits.maxSpeed,
          );
        case 'pitch':
          validated[key] = _range(
            value,
            VoiceWorkbenchLimits.minPitch,
            VoiceWorkbenchLimits.maxPitch,
          );
        case 'volume':
          validated[key] = _range(
            value,
            VoiceWorkbenchLimits.minVolume,
            VoiceWorkbenchLimits.maxVolume,
          );
        case 'instruction':
        case 'emotion':
          if (value is! String ||
              value.trim().isEmpty ||
              value.trim().length > VoiceWorkbenchLimits.maxStyleChars ||
              _control.hasMatch(value)) {
            throw const FormatException('音色风格参数无效');
          }
          validated[key] = value.trim();
      }
    }
    if (!allowEmpty && validated.isEmpty) {
      throw const FormatException('参数不能为空');
    }
    return validated;
  }

  double _range(Object? value, double min, double max) {
    if (value is! num || !value.isFinite || value < min || value > max) {
      throw const FormatException('音色参数超出允许范围');
    }
    return value.toDouble();
  }

  String _path(String template, String aiId) {
    final AiId id;
    try {
      id = AiId.parse(aiId);
    } on FormatException {
      throw const FormatException('音色工作台参数无效');
    }
    return template.replaceFirst('{aiId}', Uri.encodeComponent(id.value));
  }

  Future<Map<String, Object?>> _get(
    String template,
    String aiId, {
    required int maxResponseBytes,
  }) async {
    final path = _path(template, aiId);
    try {
      return await connection.getBoundedJson(
        path,
        maxResponseBytes: maxResponseBytes,
      );
    } on FormatException {
      throw const FormatException('音色工作台响应无效');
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

  Future<Map<String, Object?>> _write(
    String template,
    String aiId, {
    Map<String, Object?>? body,
    required int maxResponseBytes,
  }) => _mutate(
    'POST',
    template,
    aiId,
    body: body,
    maxResponseBytes: maxResponseBytes,
  );

  Future<Map<String, Object?>> _delete(
    String template,
    String aiId, {
    required int maxResponseBytes,
  }) => _mutate('DELETE', template, aiId, maxResponseBytes: maxResponseBytes);

  Future<Map<String, Object?>> _mutate(
    String method,
    String template,
    String aiId, {
    Map<String, Object?>? body,
    required int maxResponseBytes,
  }) async {
    final path = _path(template, aiId);
    try {
      return await connection.requestBoundedObject(
        method,
        path,
        body: body,
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
      );
    } on FormatException {
      throw const FormatException('音色工作台响应无效');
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

/// 装配处使用的具体客户端名（与 [VoiceWorkbenchApi] 等价）。
///
/// 页面注入类型是 [VoiceWorkbenchApiContract]，测试可注入 fake；宿主真连接
/// 用本类或 [VoiceWorkbenchApi] 均可。
class VoiceWorkbenchApiClient extends VoiceWorkbenchApi {
  VoiceWorkbenchApiClient(super.connection);
}
