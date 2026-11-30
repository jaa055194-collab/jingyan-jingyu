/// 音色工作台（FR-31，阶段七 §3.4）的纯校验与 DTO。
///
/// 只放不依赖数据库/网关的输入解析：参数白名单与范围、创建档案草稿、样本
/// 质检元数据、预览文本与 revision 选择。宿主路由（`voice_module.dart`）负责
/// 认证、AI 归属与调用 `VoiceProfiles`/`VoiceGateway`，两边共用同一份规则，
/// 避免路由与存储的校验漂移。
///
/// 这里的所有解析失败都只是 [FailureCode.invalidArgument]：调用方统一回 400，
/// 绝不回显原始输入（NFR-06）。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'voice_profiles.dart';

/// 可调整的音色参数白名单（契约 §3.4）。
const Set<String> voiceParamKeys = <String>{
  'speed',
  'pitch',
  'volume',
  'instruction',
  'emotion',
};

/// 语速范围。
const double minVoiceSpeed = 0.5;
const double maxVoiceSpeed = 2.0;

/// 音调范围（半音）。
const double minVoicePitch = -12;
const double maxVoicePitch = 12;

/// 音量范围。
const double minVoiceVolume = 0;
const double maxVoiceVolume = 2;

/// instruction/emotion 的最大字符数。
const int maxVoiceStyleChars = 200;

/// 单个标签字段（provider/model/voiceId/consentRef/grantedBy）的最大字符数。
const int maxVoiceLabelChars = 200;

/// 预览文本上限（与既有朗读路由一致）。
const int maxPreviewTextChars = 500;

/// 样本时长上限（秒），仅用于在构造 [Duration] 前拒绝离谱输入；真实门槛由
/// [validateVoiceSample] 的 10–30s 决定。
const double maxSampleDurationSeconds = 600;

final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');

bool _isLabel(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.trim() == value &&
    value.length <= maxVoiceLabelChars &&
    !_control.hasMatch(value);

bool _isStyleText(Object? value) =>
    value is String &&
    value.trim().isNotEmpty &&
    value.trim().length <= maxVoiceStyleChars &&
    !_control.hasMatch(value);

bool _isFiniteNumInRange(Object? value, double min, double max) =>
    value is num && value.isFinite && value >= min && value <= max;

/// 校验参数白名单与范围；返回冻结后的参数。
///
/// [allowEmpty] 为 true 时接受空对象（创建档案的 `params?` 可省略）；登记新
/// 参数（stage）必须至少有一个键，否则视为无意义请求 400。
Result<Map<String, Object?>> validateVoiceParams(
  Object? raw, {
  bool allowEmpty = false,
}) {
  if (raw is! Map) {
    return err<Map<String, Object?>>(
      FailureCode.invalidArgument,
      'params 必须是对象',
    );
  }
  final parsed = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String || !voiceParamKeys.contains(key)) {
      return err<Map<String, Object?>>(
        FailureCode.invalidArgument,
        '存在白名单外的音色参数',
      );
    }
    final value = entry.value;
    switch (key) {
      case 'speed':
        if (!_isFiniteNumInRange(value, minVoiceSpeed, maxVoiceSpeed)) {
          return err<Map<String, Object?>>(
            FailureCode.invalidArgument,
            'speed 必须在 0.5–2.0 之间',
          );
        }
        parsed[key] = (value! as num).toDouble();
      case 'pitch':
        if (!_isFiniteNumInRange(value, minVoicePitch, maxVoicePitch)) {
          return err<Map<String, Object?>>(
            FailureCode.invalidArgument,
            'pitch 必须在 -12–12 之间',
          );
        }
        parsed[key] = (value! as num).toDouble();
      case 'volume':
        if (!_isFiniteNumInRange(value, minVoiceVolume, maxVoiceVolume)) {
          return err<Map<String, Object?>>(
            FailureCode.invalidArgument,
            'volume 必须在 0–2 之间',
          );
        }
        parsed[key] = (value! as num).toDouble();
      case 'instruction':
      case 'emotion':
        if (!_isStyleText(value)) {
          return err<Map<String, Object?>>(
            FailureCode.invalidArgument,
            '$key 必须为非空且不超过 200 字的文本',
          );
        }
        parsed[key] = (value! as String).trim();
    }
  }
  if (!allowEmpty && parsed.isEmpty) {
    return err<Map<String, Object?>>(
      FailureCode.invalidArgument,
      'params 不能为空',
    );
  }
  return Ok<Map<String, Object?>>(Map<String, Object?>.unmodifiable(parsed));
}

/// 创建工作台档案的输入草稿。
class VoiceProfileDraft {
  const VoiceProfileDraft({
    required this.provider,
    required this.model,
    required this.voiceId,
    required this.consentRef,
    required this.grantedBy,
    required this.params,
  });

  final String provider;
  final String model;
  final String voiceId;
  final String consentRef;
  final String grantedBy;
  final Map<String, Object?> params;
}

/// 解析 `POST Routes.aiVoiceProfile` 的严格白名单 body。
///
/// 字段集合恰为 `{provider,model,voiceId,consentRef,grantedBy,params?}`；未知
/// 字段一律 400（例如误配 `apiKey`），绝不做静默忽略。
Result<VoiceProfileDraft> parseVoiceProfileDraft(Map<String, Object?> json) {
  const fields = <String>{
    'provider',
    'model',
    'voiceId',
    'consentRef',
    'grantedBy',
    'params',
  };
  if (json.keys.any((key) => !fields.contains(key))) {
    return err<VoiceProfileDraft>(
      FailureCode.invalidArgument,
      '存在白名单外的字段',
    );
  }
  final provider = json['provider'];
  final model = json['model'];
  final voiceId = json['voiceId'];
  final consentRef = json['consentRef'];
  final grantedBy = json['grantedBy'];
  if (!_isLabel(provider) ||
      !_isLabel(model) ||
      !_isLabel(voiceId) ||
      !_isLabel(consentRef) ||
      !_isLabel(grantedBy)) {
    return err<VoiceProfileDraft>(
      FailureCode.invalidArgument,
      'provider/model/voiceId/consentRef/grantedBy 必须为非空标签',
    );
  }
  var params = const <String, Object?>{};
  if (json['params'] != null) {
    final parsed = validateVoiceParams(json['params'], allowEmpty: true);
    if (parsed.isErr) return Err<VoiceProfileDraft>(parsed.failureOrNull!);
    params = parsed.value;
  }
  return Ok<VoiceProfileDraft>(
    VoiceProfileDraft(
      provider: provider! as String,
      model: model! as String,
      voiceId: voiceId! as String,
      consentRef: consentRef! as String,
      grantedBy: grantedBy! as String,
      params: params,
    ),
  );
}

/// 解析 `POST Routes.aiVoiceProfileParams` 的 `{params}` body。
Result<Map<String, Object?>> parseStageParamsBody(Map<String, Object?> json) {
  if (json.length != 1 || !json.containsKey('params')) {
    return err<Map<String, Object?>>(
      FailureCode.invalidArgument,
      'body 必须恰为 {params}',
    );
  }
  return validateVoiceParams(json['params']);
}

/// 导入样本的输入草稿。
class VoiceSampleDraft {
  const VoiceSampleDraft({required this.sample, required this.consentRef});

  final VoiceSampleMeta sample;
  final String consentRef;
}

/// 解析 `POST Routes.aiVoiceProfileSamples` 的样本质检元数据。
///
/// 必填 `{durationSeconds,sampleRateHz,channels,consentRef}`，可选
/// `{hasBgm,hasReverb,silenceRatio,clippingRatio,snrDb,multiVoice}`；类型与
/// 范围先做有界校验，再交给 [validateVoiceSample] 判定 10–30s/单声道等门槛。
Result<VoiceSampleDraft> parseVoiceSampleDraft(Map<String, Object?> json) {
  const required = <String>{
    'durationSeconds',
    'sampleRateHz',
    'channels',
    'consentRef',
  };
  const optional = <String>{
    'hasBgm',
    'hasReverb',
    'silenceRatio',
    'clippingRatio',
    'snrDb',
    'multiVoice',
  };
  if (required.any((key) => !json.containsKey(key)) ||
      json.keys.any((key) => !required.contains(key) && !optional.contains(key))) {
    return err<VoiceSampleDraft>(
      FailureCode.invalidArgument,
      '样本元数据字段不完整或含白名单外字段',
    );
  }
  final seconds = json['durationSeconds'];
  final sampleRateHz = json['sampleRateHz'];
  final channels = json['channels'];
  final consentRef = json['consentRef'];
  if (seconds is! num ||
      !seconds.isFinite ||
      seconds <= 0 ||
      seconds > maxSampleDurationSeconds ||
      sampleRateHz is! int ||
      sampleRateHz < 1 ||
      sampleRateHz > 384000 ||
      channels is! int ||
      channels < 1 ||
      channels > 8 ||
      !_isLabel(consentRef)) {
    return err<VoiceSampleDraft>(
      FailureCode.invalidArgument,
      '样本元数据类型或范围非法',
    );
  }
  bool? flag(String key) {
    final value = json[key];
    if (value == null) return false;
    return value is bool ? value : null;
  }

  double? ratio(String key) {
    final value = json[key];
    if (value == null) return 0;
    return _isFiniteNumInRange(value, 0, 1) ? (value as num).toDouble() : null;
  }

  double? snr() {
    final value = json['snrDb'];
    if (value == null) return 30;
    return _isFiniteNumInRange(value, -20, 120)
        ? (value as num).toDouble()
        : null;
  }

  final hasBgm = flag('hasBgm');
  final hasReverb = flag('hasReverb');
  final multiVoice = flag('multiVoice');
  final silenceRatio = ratio('silenceRatio');
  final clippingRatio = ratio('clippingRatio');
  final snrDb = snr();
  if (hasBgm == null ||
      hasReverb == null ||
      multiVoice == null ||
      silenceRatio == null ||
      clippingRatio == null ||
      snrDb == null) {
    return err<VoiceSampleDraft>(
      FailureCode.invalidArgument,
      '样本可选项类型或范围非法',
    );
  }
  return Ok<VoiceSampleDraft>(
    VoiceSampleDraft(
      consentRef: consentRef as String,
      sample: VoiceSampleMeta(
        duration: Duration(microseconds: (seconds * 1000000).round()),
        sampleRateHz: sampleRateHz,
        channels: channels,
        hasBgm: hasBgm,
        hasReverb: hasReverb,
        silenceRatio: silenceRatio,
        clippingRatio: clippingRatio,
        snrDb: snrDb,
        multiVoice: multiVoice,
      ),
    ),
  );
}

/// 校验预览文本：1–500 字、去首尾空白后非空、禁控制字符。
Result<String> parsePreviewText(Object? raw) {
  if (raw is! String) {
    return err<String>(FailureCode.invalidArgument, 'text 必须是字符串');
  }
  final text = raw.trim();
  if (text.isEmpty ||
      text.length > maxPreviewTextChars ||
      _control.hasMatch(text)) {
    return err<String>(
      FailureCode.invalidArgument,
      'text 必须为 1–500 字且不含控制字符',
    );
  }
  return Ok<String>(text);
}

/// 解析预览 revision 选择：缺省/`current` → 当前生效；`pending` → 待生效。
Result<bool> parsePreviewRevision(Object? raw) {
  if (raw == null || raw == 'current') return const Ok<bool>(false);
  if (raw == 'pending') return const Ok<bool>(true);
  return err<bool>(
    FailureCode.invalidArgument,
    "revision 只能是 'current' 或 'pending'",
  );
}

/// 解析回滚目标 revision（正整数、有界）。
Result<int> parseRollbackRevision(Object? raw) {
  if (raw is int && raw >= 1 && raw <= 0x7fffffff) return Ok<int>(raw);
  return err<int>(FailureCode.invalidArgument, 'revision 必须是正整数');
}
