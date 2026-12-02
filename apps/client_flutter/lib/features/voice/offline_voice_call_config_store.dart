import '../../net/direct_doubao_voice_api.dart';
import '../../net/direct_voice_api.dart';

typedef OfflineVoiceRecordValues = ({
  DirectAsrConfig? asr,
  DirectTtsConfig? tts,
  DirectDoubaoVoiceConfig? doubao,
});

Map<String, Object?> encodeOfflineVoiceRecord(
  DirectAsrConfig asr,
  DirectTtsConfig tts,
) => {
  'version': 1,
  'asr': {'endpoint': asr.endpoint, 'model': asr.model, 'key': asr.apiKey},
  'tts': {
    'endpoint': tts.endpoint,
    'model': tts.model,
    'key': tts.apiKey,
    'voice': tts.voice,
    'responseFormat': tts.responseFormat,
    'mime': tts.mime,
  },
};

Map<String, Object?> encodeOfflineDoubaoVoiceRecord(
  DirectDoubaoVoiceConfig config,
) => {
  'version': 2,
  'provider': 'doubao',
  'key': config.apiKey,
  'asr': {'endpoint': config.asrEndpoint, 'resourceId': config.asrResourceId},
  'tts': {
    'endpoint': config.ttsEndpoint,
    'resourceId': config.ttsResourceId,
    'model': config.model,
    'voice': config.voice,
    'format': config.format,
    'sampleRate': config.sampleRate,
  },
};

OfflineVoiceRecordValues decodeOfflineVoiceRecord(Map<String, Object?> record) {
  const invalid = FormatException('Invalid offline voice record');
  try {
    if (record['version'] == 1) {
      if (record.length != 3 ||
          !record.keys.every(
            (key) => const {'version', 'asr', 'tts'}.contains(key),
          )) {
        throw invalid;
      }
      final asr = _section(record['asr'], const {'endpoint', 'model', 'key'});
      final tts = _section(record['tts'], const {
        'endpoint',
        'model',
        'key',
        'voice',
        'responseFormat',
        'mime',
      });
      return (
        asr: DirectAsrConfig(
          endpoint: _string(asr, 'endpoint'),
          model: _string(asr, 'model'),
          apiKey: _string(asr, 'key'),
        ),
        tts: DirectTtsConfig(
          endpoint: _string(tts, 'endpoint'),
          model: _string(tts, 'model'),
          apiKey: _string(tts, 'key'),
          voice: _string(tts, 'voice'),
          responseFormat: _string(tts, 'responseFormat'),
          mime: _string(tts, 'mime'),
        ),
        doubao: null,
      );
    }
    if (record['version'] == 2 && record['provider'] == 'doubao') {
      if (record.length != 5 ||
          !record.keys.every(
            (key) => const {
              'version',
              'provider',
              'key',
              'asr',
              'tts',
            }.contains(key),
          )) {
        throw invalid;
      }
      final asr = _section(record['asr'], const {'endpoint', 'resourceId'});
      final tts = _section(record['tts'], const {
        'endpoint',
        'resourceId',
        'model',
        'voice',
        'format',
        'sampleRate',
      });
      return (
        asr: null,
        tts: null,
        doubao: DirectDoubaoVoiceConfig(
          apiKey: _string(record, 'key'),
          asrEndpoint: _string(asr, 'endpoint'),
          asrResourceId: _string(asr, 'resourceId'),
          ttsEndpoint: _string(tts, 'endpoint'),
          ttsResourceId: _string(tts, 'resourceId'),
          voice: _string(tts, 'voice'),
          model: _string(tts, 'model'),
          format: _string(tts, 'format'),
          sampleRate: _int(tts, 'sampleRate'),
        ),
      );
    }
    throw invalid;
  } on ArgumentError {
    throw invalid;
  }
}

Map<String, Object?> _section(Object? value, Set<String> keys) {
  if (value is! Map<String, Object?> ||
      value.length != keys.length ||
      !value.keys.every(keys.contains)) {
    throw const FormatException('Invalid offline voice record');
  }
  return value;
}

String _string(Map<String, Object?> section, String key) {
  final value = section[key];
  if (value is! String) {
    throw const FormatException('Invalid offline voice record');
  }
  return value;
}

int _int(Map<String, Object?> section, String key) {
  final value = section[key];
  if (value is! int) {
    throw const FormatException('Invalid offline voice record');
  }
  return value;
}
