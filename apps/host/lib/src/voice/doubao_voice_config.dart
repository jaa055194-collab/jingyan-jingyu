/// 本机豆包语音厂商配置（M08，FR-30/31、NFR-06）。
///
/// 密钥只从**本机**读取：数据目录下的 `voice-vendor.json`（仓库外；默认
/// `JINGYU_DATA_DIR`，生产建议 `%LOCALAPPDATA%\Jingyu\host-data`）或进程环境
/// 变量。代码、测试、文档与日志都不包含任何真实密钥；[toString] 永远脱敏。
///
/// 文件示例（键名与 [fromJson] 一致，不含注释）：
/// ```json
/// {
///   "apiKey": "...",
///   "ttsResourceId": "seed-tts-2.0",
///   "asrResourceId": "volc.seedasr.sauc.duration",
///   "defaultSpeaker": "zh_female_gaolengyujie_uranus_bigtts",
///   "voiceModel": "seed-tts-2.0-standard",
///   "consentRef": "local-owner-doubao-voice",
///   "params": {"format": "mp3", "sample_rate": 24000}
/// }
/// ```
library;

import 'dart:convert';
import 'dart:io';

/// 豆包语音厂商配置。不可变；只保存本机凭据引用，不写回任何位置。
class DoubaoVoiceVendorConfig {
  const DoubaoVoiceVendorConfig({
    required this.apiKey,
    this.ttsResourceId = defaultTtsResourceId,
    this.asrResourceId = defaultAsrResourceId,
    this.ttsEndpoint = defaultTtsEndpoint,
    this.asrEndpoint = defaultAsrEndpoint,
    this.defaultSpeaker = '',
    this.voiceModel = defaultVoiceModel,
    this.consentRef = defaultConsentRef,
    this.params = const <String, Object?>{},
  });

  static const String defaultTtsEndpoint =
      'wss://openspeech.bytedance.com/api/v3/tts/bidirection';
  static const String defaultAsrEndpoint =
      'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream';
  static const String defaultTtsResourceId = 'seed-tts-2.0';
  static const String defaultAsrResourceId = 'volc.seedasr.sauc.duration';
  static const String defaultVoiceModel = 'seed-tts-2.0-standard';
  static const String defaultConsentRef = 'local-owner-doubao-voice';
  static const String fileName = 'voice-vendor.json';

  /// 厂商 API Key；任何输出/日志都必须先脱敏。
  final String apiKey;

  final String ttsResourceId;
  final String asrResourceId;
  final String ttsEndpoint;
  final String asrEndpoint;

  /// 新建 AI 音色档案时使用的默认音色（发言者/复刻音色 id）。
  final String defaultSpeaker;

  /// 传给 TTS 的 model 参数（默认标准 2.0 音色模型）。
  final String voiceModel;

  /// 音色同意声明引用；本地配置即视为操作者本人已同意。
  final String consentRef;

  /// TTS 默认参数（format/sample_rate/speech_rate/loudness_rate/pitch 等）。
  final Map<String, Object?> params;

  bool get isConfigured => apiKey.trim().isNotEmpty;

  bool get ttsConfigured =>
      isConfigured && ttsResourceId.trim().isNotEmpty && defaultSpeaker.trim().isNotEmpty;

  bool get asrConfigured =>
      isConfigured && asrResourceId.trim().isNotEmpty;

  /// 数据目录下的本机配置文件路径。
  static String pathForDataDir(String dataDir) =>
      '$dataDir${Platform.pathSeparator}$fileName';

  /// 严格、无语义歧义的本地配置文件解析；缺字段用默认值，空白视为未配置。
  factory DoubaoVoiceVendorConfig.fromJson(Map<String, Object?> json) {
    String text(String key, String fallback) {
      final value = json[key];
      return value is String ? value.trim() : fallback;
    }

    Object? paramsValue = json['params'];
    final params = <String, Object?>{};
    if (paramsValue is Map) {
      for (final entry in paramsValue.entries) {
        if (entry.key is String) params[entry.key as String] = entry.value;
      }
    }
    return DoubaoVoiceVendorConfig(
      apiKey: text('apiKey', ''),
      ttsResourceId: text('ttsResourceId', defaultTtsResourceId),
      asrResourceId: text('asrResourceId', defaultAsrResourceId),
      ttsEndpoint: text('ttsEndpoint', defaultTtsEndpoint),
      asrEndpoint: text('asrEndpoint', defaultAsrEndpoint),
      defaultSpeaker: text('defaultSpeaker', ''),
      voiceModel: text('voiceModel', defaultVoiceModel),
      consentRef: text('consentRef', defaultConsentRef),
      params: Map<String, Object?>.unmodifiable(params),
    );
  }

  /// 从环境变量覆盖（仅进程本地；测试与显式部署用）：
  /// `JINGYU_VOICE_API_KEY`、`JINGYU_VOICE_TTS_RESOURCE_ID`、
  /// `JINGYU_VOICE_ASR_RESOURCE_ID`、`JINGYU_VOICE_TTS_ENDPOINT`、
  /// `JINGYU_VOICE_ASR_ENDPOINT`、`JINGYU_VOICE_DEFAULT_SPEAKER`、
  /// `JINGYU_VOICE_MODEL`、`JINGYU_VOICE_CONSENT_REF`。
  DoubaoVoiceVendorConfig withEnvironment(Map<String, String> environment) {
    String env(String key) => (environment[key] ?? '').trim();
    String pick(String key, String current) {
      final value = env(key);
      return value.isEmpty ? current : value;
    }

    final updated = DoubaoVoiceVendorConfig(
      apiKey: pick('JINGYU_VOICE_API_KEY', apiKey),
      ttsResourceId: pick('JINGYU_VOICE_TTS_RESOURCE_ID', ttsResourceId),
      asrResourceId: pick('JINGYU_VOICE_ASR_RESOURCE_ID', asrResourceId),
      ttsEndpoint: pick('JINGYU_VOICE_TTS_ENDPOINT', ttsEndpoint),
      asrEndpoint: pick('JINGYU_VOICE_ASR_ENDPOINT', asrEndpoint),
      defaultSpeaker: pick('JINGYU_VOICE_DEFAULT_SPEAKER', defaultSpeaker),
      voiceModel: pick('JINGYU_VOICE_MODEL', voiceModel),
      consentRef: pick('JINGYU_VOICE_CONSENT_REF', consentRef),
      params: params,
    );
    return updated.isConfigured ? updated : this;
  }

  /// 读取本机数据目录下的配置文件并合并环境变量覆盖。
  ///
  /// 文件不存在/不可读/JSON 无效都按“未配置”处理（返回 null），只通过
  /// [onWarning] 报告不含密钥的简短原因；绝不抛异常阻塞宿主启动。
  static Future<DoubaoVoiceVendorConfig?> load({
    required String dataDir,
    Map<String, String> environment = const <String, String>{},
    void Function(String reason)? onWarning,
  }) async {
    DoubaoVoiceVendorConfig? fromFile;
    final path = pathForDataDir(dataDir);
    try {
      final file = File(path);
      if (await file.exists()) {
        final raw = await file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          fromFile = DoubaoVoiceVendorConfig.fromJson(
            decoded.cast<String, Object?>(),
          );
        } else {
          onWarning?.call('语音厂商配置不是对象，按未配置处理');
        }
      }
    } on FileSystemException {
      onWarning?.call('语音厂商配置不可读，按未配置处理');
    } on FormatException {
      onWarning?.call('语音厂商配置 JSON 无效，按未配置处理');
    } catch (_) {
      // 任何解析/类型异常都不得阻塞宿主启动；警告不含文件内容或密钥。
      onWarning?.call('语音厂商配置无效，按未配置处理');
    }
    final base = fromFile ?? const DoubaoVoiceVendorConfig(apiKey: '');
    final merged = base.withEnvironment(environment);
    if (!merged.isConfigured) return null;
    return merged;
  }

  /// 绝不输出 apiKey；供日志/调试测试使用。
  @override
  String toString() =>
      'DoubaoVoiceVendorConfig(apiKey: <redacted>, ttsResourceId: '
      '$ttsResourceId, asrResourceId: $asrResourceId, '
      'defaultSpeaker: $defaultSpeaker, voiceModel: $voiceModel)';
}
