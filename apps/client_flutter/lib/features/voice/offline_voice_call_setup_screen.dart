import 'package:material_ui/material_ui.dart';

import '../../net/direct_doubao_voice_api.dart';
import '../../net/direct_voice_api.dart';

typedef OfflineVoiceConfigSave = Future<void> Function(
  DirectAsrConfig asr,
  DirectTtsConfig tts,
);

typedef OfflineDoubaoVoiceConfigSave = Future<void> Function(
  DirectDoubaoVoiceConfig config,
);

enum _OfflineVoiceProvider { openAi, doubao }

/// One-time, explicit direct-voice setup. The cached chat record is used only
/// to derive editable provider paths; chat credentials are never rendered or
/// copied silently into a voice configuration.
class OfflineVoiceCallSetupScreen extends StatefulWidget {
  const OfflineVoiceCallSetupScreen({
    super.key,
    required this.chatRecord,
    this.savedRecord,
    this.session,
    this.isCurrent,
    required this.onSave,
    this.onSaveDoubao,
  });

  final Map<String, Object?> chatRecord;
  final Map<String, Object?>? savedRecord;
  final Listenable? session;
  final bool Function()? isCurrent;
  final OfflineVoiceConfigSave onSave;
  final OfflineDoubaoVoiceConfigSave? onSaveDoubao;

  @override
  State<OfflineVoiceCallSetupScreen> createState() =>
      _OfflineVoiceCallSetupScreenState();
}

class _OfflineVoiceCallSetupScreenState
    extends State<OfflineVoiceCallSetupScreen> {
  late final TextEditingController _asrEndpoint;
  late final TextEditingController _asrModel;
  late final TextEditingController _asrKey;
  late final TextEditingController _ttsEndpoint;
  late final TextEditingController _ttsModel;
  late final TextEditingController _ttsKey;
  late final TextEditingController _voice;
  late final TextEditingController _doubaoAsrEndpoint;
  late final TextEditingController _doubaoAsrResourceId;
  late final TextEditingController _doubaoKey;
  late final TextEditingController _doubaoTtsEndpoint;
  late final TextEditingController _doubaoTtsResourceId;
  late final TextEditingController _doubaoModel;
  late final TextEditingController _doubaoVoice;
  var _provider = _OfflineVoiceProvider.openAi;
  bool _saving = false;
  bool _valid = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    final saved = widget.savedRecord;
    _provider = saved?['provider'] == 'doubao'
        ? _OfflineVoiceProvider.doubao
        : _OfflineVoiceProvider.openAi;
    final savedAsr = saved?['asr'];
    final savedTts = saved?['tts'];
    String? savedString(Map<Object?, Object?>? section, String key) {
      final value = section?[key];
      return value is String && value.trim().isNotEmpty ? value : null;
    }

    final asrSection = savedAsr is Map ? savedAsr : null;
    final ttsSection = savedTts is Map ? savedTts : null;
    _asrEndpoint = TextEditingController(
      text:
          savedString(asrSection, 'endpoint') ??
          _audioEndpoint('audio/transcriptions'),
    );
    _asrModel = TextEditingController(
      text: savedString(asrSection, 'model') ?? '',
    );
    _asrKey = TextEditingController();
    _ttsEndpoint = TextEditingController(
      text:
          savedString(ttsSection, 'endpoint') ?? _audioEndpoint('audio/speech'),
    );
    _ttsModel = TextEditingController(
      text: savedString(ttsSection, 'model') ?? '',
    );
    _ttsKey = TextEditingController();
    _voice = TextEditingController(
      text: savedString(ttsSection, 'voice') ?? '',
    );
    _doubaoAsrEndpoint = TextEditingController(
      text:
          savedString(asrSection, 'endpoint') ??
          'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream',
    );
    _doubaoAsrResourceId = TextEditingController(
      text: savedString(asrSection, 'resourceId') ?? '',
    );
    _doubaoKey = TextEditingController();
    _doubaoTtsEndpoint = TextEditingController(
      text:
          savedString(ttsSection, 'endpoint') ??
          'wss://openspeech.bytedance.com/api/v3/tts/bidirection',
    );
    _doubaoTtsResourceId = TextEditingController(
      text: savedString(ttsSection, 'resourceId') ?? '',
    );
    _doubaoModel = TextEditingController(
      text: savedString(ttsSection, 'model') ?? '',
    );
    _doubaoVoice = TextEditingController(
      text: savedString(ttsSection, 'voice') ?? '',
    );
    _valid = widget.isCurrent?.call() ?? true;
    widget.session?.addListener(_sessionChanged);
    if (!_valid) {
      _clearDrafts();
      _dismissInvalidRoute();
    }
  }

  List<TextEditingController> get _allControllers => [
    _asrEndpoint,
    _asrModel,
    _asrKey,
    _ttsEndpoint,
    _ttsModel,
    _ttsKey,
    _voice,
    _doubaoAsrEndpoint,
    _doubaoAsrResourceId,
    _doubaoKey,
    _doubaoTtsEndpoint,
    _doubaoTtsResourceId,
    _doubaoModel,
    _doubaoVoice,
  ];

  void _clearDrafts() {
    for (final controller in _allControllers) {
      controller.clear();
    }
  }

  void _sessionChanged() {
    if (!mounted || (widget.isCurrent?.call() ?? true)) return;
    _valid = false;
    _clearDrafts();
    setState(() {});
    _dismissInvalidRoute();
  }

  void _dismissInvalidRoute() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route?.canPop == true) Navigator.of(context).pop();
    });
  }

  String _audioEndpoint(String suffix) {
    final endpoint = widget.chatRecord['endpoint'];
    if (endpoint is! String || !endpoint.endsWith('/chat/completions')) {
      return '';
    }
    final base = endpoint.substring(
      0,
      endpoint.length - '/chat/completions'.length,
    );
    return '$base/$suffix';
  }

  @override
  void dispose() {
    widget.session?.removeListener(_sessionChanged);
    for (final controller in _allControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!_valid || !(widget.isCurrent?.call() ?? true)) {
      _sessionChanged();
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (_provider == _OfflineVoiceProvider.doubao) {
        final save = widget.onSaveDoubao;
        if (save == null) throw StateError('Doubao save is not connected');
        await save(
          DirectDoubaoVoiceConfig(
            apiKey: _doubaoKey.text,
            asrEndpoint: _doubaoAsrEndpoint.text.trim(),
            asrResourceId: _doubaoAsrResourceId.text.trim(),
            ttsEndpoint: _doubaoTtsEndpoint.text.trim(),
            ttsResourceId: _doubaoTtsResourceId.text.trim(),
            voice: _doubaoVoice.text.trim(),
            model: _doubaoModel.text.trim(),
            format: 'wav',
            sampleRate: 16000,
          ),
        );
        return;
      }
      final asr = DirectAsrConfig(
        endpoint: _asrEndpoint.text.trim(),
        model: _asrModel.text.trim(),
        apiKey: _asrKey.text,
      );
      final tts = DirectTtsConfig(
        endpoint: _ttsEndpoint.text.trim(),
        model: _ttsModel.text.trim(),
        apiKey: _ttsKey.text,
        voice: _voice.text.trim(),
        responseFormat: 'wav',
        mime: 'audio/wav',
      );
      await widget.onSave(asr, tts);
    } on ArgumentError {
      if (mounted) {
        setState(
          () => _error = _provider == _OfflineVoiceProvider.doubao
              ? '请完整填写有效的 WSS 地址、资源 ID、模型、密钥和固定音色。'
              : '请完整填写有效的 HTTPS 地址、模型、密钥和固定音色。',
        );
      }
    } on Object {
      if (mounted) {
        setState(() => _error = '语音设置未保存，请重试；原有设置不变。');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _selectProvider(_OfflineVoiceProvider provider) {
    if (_saving || provider == _provider) return;
    setState(() {
      _provider = provider;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_valid) {
      return Scaffold(
        appBar: AppBar(title: const Text('本机语音通话设置')),
        body: const Center(child: Text('会话已失效，请解锁后重新进入。')),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('本机语音通话设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            '宿主不可用时，手机直接连接你指定的 ASR、聊天与 TTS 服务。'
            '模型和固定音色不自动猜测；密钥只写入当前本人 AI 的加密本机空间。',
          ),
          const SizedBox(height: 16),
          const Text('语音服务提供方'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ChoiceChip(
                key: const Key('offline-voice-provider-openai'),
                label: const Text('OpenAI 兼容'),
                selected: _provider == _OfflineVoiceProvider.openAi,
                onSelected: (_) =>
                    _selectProvider(_OfflineVoiceProvider.openAi),
              ),
              ChoiceChip(
                key: const Key('offline-voice-provider-doubao'),
                label: const Text('豆包（火山引擎）'),
                selected: _provider == _OfflineVoiceProvider.doubao,
                onSelected: (_) =>
                    _selectProvider(_OfflineVoiceProvider.doubao),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_provider == _OfflineVoiceProvider.openAi) ...[
            _field(
              'offline-voice-asr-endpoint',
              _asrEndpoint,
              'ASR HTTPS 地址',
              obscure: false,
            ),
            _field(
              'offline-voice-asr-model',
              _asrModel,
              'ASR 模型',
              obscure: false,
            ),
            _field(
              'offline-voice-asr-key',
              _asrKey,
              'ASR API 密钥',
              obscure: true,
            ),
            const SizedBox(height: 16),
            _field(
              'offline-voice-tts-endpoint',
              _ttsEndpoint,
              'TTS HTTPS 地址',
              obscure: false,
            ),
            _field(
              'offline-voice-tts-model',
              _ttsModel,
              'TTS 模型',
              obscure: false,
            ),
            _field(
              'offline-voice-tts-key',
              _ttsKey,
              'TTS API 密钥',
              obscure: true,
            ),
            _field(
              'offline-voice-fixed-voice',
              _voice,
              '固定音色 voice',
              obscure: false,
            ),
          ] else ...[
            _field(
              'offline-voice-doubao-asr-endpoint',
              _doubaoAsrEndpoint,
              '豆包 ASR WSS 地址',
              obscure: false,
            ),
            _field(
              'offline-voice-doubao-asr-resource-id',
              _doubaoAsrResourceId,
              '豆包 ASR resourceId',
              obscure: false,
            ),
            _field(
              'offline-voice-doubao-key',
              _doubaoKey,
              '豆包 API 密钥',
              obscure: true,
            ),
            const SizedBox(height: 16),
            _field(
              'offline-voice-doubao-tts-endpoint',
              _doubaoTtsEndpoint,
              '豆包 TTS WSS 地址',
              obscure: false,
            ),
            _field(
              'offline-voice-doubao-tts-resource-id',
              _doubaoTtsResourceId,
              '豆包 TTS resourceId',
              obscure: false,
            ),
            _field(
              'offline-voice-doubao-model',
              _doubaoModel,
              '豆包 voiceModel',
              obscure: false,
            ),
            _field(
              'offline-voice-doubao-fixed-voice',
              _doubaoVoice,
              '豆包固定音色 voice',
              obscure: false,
            ),
          ],
          Text(
            _provider == _OfflineVoiceProvider.doubao
                ? '音频格式：WAV（audio/wav） · 采样率：16000 Hz'
                : '音频格式：WAV（audio/wav）',
          ),
          const SizedBox(height: 16),
          if (_error != null) ...[
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 8),
          ],
          FilledButton.icon(
            key: const Key('offline-voice-save'),
            onPressed: _saving ? null : _save,
            icon: const Icon(Icons.save_outlined),
            label: Text(_saving ? '正在保存…' : '保存语音设置'),
          ),
        ],
      ),
    );
  }

  Widget _field(
    String key,
    TextEditingController controller,
    String label, {
    required bool obscure,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: TextFormField(
      key: Key(key),
      controller: controller,
      obscureText: obscure,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    ),
  );
}
