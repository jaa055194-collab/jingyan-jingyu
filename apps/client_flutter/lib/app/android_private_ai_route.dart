import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../features/chat/android_private_ai_screen.dart';
import '../features/plugins/agent_tool_confirmation_dialog.dart';
import '../features/plugins/plugin_agent_bridge.dart';
import '../features/plugins/plugin_document.dart';
import '../features/plugins/plugin_page_screen.dart';
import '../features/plugins/work_mode_skills.dart';
import '../features/voice/offline_voice_call.dart';
import '../features/voice/offline_voice_call_config_store.dart';
import '../features/voice/offline_voice_call_route.dart';
import '../features/voice/offline_voice_call_setup_screen.dart';
import '../net/android_private_chat_sync_api.dart';
import '../net/android_private_model_api.dart';
import '../net/owner_ai_direct_api.dart';
import '../net/owner_ai_readiness_api.dart';
import '../net/owner_model_proactive_api.dart';
import '../net/owner_reply_preferences_api.dart';
import '../net/owner_rule_greeting_api.dart';
import '../net/owner_social_level_api.dart';
import 'android_private_ai_chat_controller.dart';
import 'android_private_ai_chat_port.dart';
import 'runtime.dart';
import 'shell_view_model.dart';
import 'voice_media.dart';

/// Builds one Android-only self-AI route. The route owns controller disposal and
/// never publishes into the ordinary conversation list.
class AndroidPrivateAiRoute extends StatefulWidget {
  const AndroidPrivateAiRoute({
    super.key,
    required this.runtime,
    required this.ai,
    required this.interaction,
  });

  final ClientRuntime runtime;
  final ShellOwnedAi ai;
  final Object interaction;

  @override
  State<AndroidPrivateAiRoute> createState() => _AndroidPrivateAiRouteState();
}

class _AndroidPrivateAiRouteState extends State<AndroidPrivateAiRoute> {
  late final AndroidPrivateAiChatController chat;
  late final PluginAgentToolBridge _agentBridge;
  final AndroidPrivateModelApi _model = AndroidPrivateModelApi();
  PluginDocumentPayload? _document;
  var _openingWorkbench = false;

  @override
  void initState() {
    super.initState();
    final runtime = widget.runtime;
    final ai = widget.ai;
    final owner = runtime.connectedAccountId;
    final session = runtime.ownAiSessionContext;
    // The hub checks widget.interaction when opening this route. The direct
    // consent epoch is for one explicit consent confirmation and also changes
    // on lifecycle/directory refreshes; it is not this chat's session lease.
    bool isCurrent() =>
        mounted &&
        runtime.authenticated &&
        !runtime.locked &&
        runtime.connectedAccountId == owner &&
        runtime.ownAiSessionContext == session &&
        runtime.ownAiAccounts.any(
          (row) => row.accountId == ai.accountId && !row.disabled,
        );
    _agentBridge = PluginAgentToolBridge(
      enabled: () =>
          runtime.pluginControllerReady &&
          runtime.pluginController.agentEnabled,
      tools: () => runtime.pluginControllerReady
          ? runtime.pluginController.agentTools
          : const [],
      confirm: _confirmAgentTool,
      callTool: (name, arguments) {
        if (!runtime.pluginControllerReady) {
          throw const AgentToolAccessException();
        }
        return runtime.pluginController.callAgentTool(name, arguments);
      },
    );
    chat = AndroidPrivateAiChatController(
      aiName: ai.displayName,
      session: runtime,
      isSessionCurrent: isCurrent,
      isHostOnline: () => runtime.online,
      read: () => runtime.readAndroidPrivateAiVault('chat', ai.accountId),
      write: (record) =>
          runtime.writeAndroidPrivateAiVault('chat', ai.accountId, record),
      loadProfile: () => _loadProfile(runtime, ai, owner, isCurrent),
      loadBehavior: (profile) => _loadBehavior(runtime, profile, isCurrent),
      parseEndpoint: AndroidPrivateModelApi.parseEndpoint,
      generate: (endpoint, model, key, persona, text, history) => _model.reply(
        endpoint: endpoint,
        model: model,
        apiKey: key,
        persona: persona,
        text: text,
        history: history,
      ),
      generateStream: (endpoint, model, key, persona, text, history) =>
          _model.replyStream(
            endpoint: endpoint,
            model: model,
            apiKey: key,
            persona: persona,
            text: text,
            history: history,
          ),
      agentEnabled: () => _agentBridge.enabled,
      agentTools: () => _agentBridge.tools,
      callAgentTool: _agentBridge.call,
      generateAgent:
          (endpoint, model, key, persona, text, history, tools, callTool) =>
              _model.replyAgent(
                endpoint: endpoint,
                model: model,
                apiKey: key,
                persona: persona,
                text: text,
                history: history,
                tools: tools,
                callTool: callTool,
              ),
      generateAgentStream:
          (endpoint, model, key, persona, text, history, tools, callTool) =>
              _model.replyAgentStream(
                endpoint: endpoint,
                model: model,
                apiKey: key,
                persona: persona,
                text: text,
                history: history,
                tools: tools,
                callTool: callTool,
              ),
      closeModel: _model.close,
      list: (profile, after) {
        final connection = runtime.connection;
        if (connection == null) throw const FormatException('宿主未连接');
        return AndroidPrivateChatSyncApi(connection).list(profile, after);
      },
      push: (profile, id, user, assistant) {
        final connection = runtime.connection;
        if (connection == null) throw const FormatException('宿主未连接');
        return AndroidPrivateChatSyncApi(connection)
            .push(profile, exchangeId: id, user: user, assistant: assistant);
      },
      modePrompt: (mode) => workModePromptFor(
        runtime.pluginControllerReady ? runtime.pluginController : null,
        mode,
      ),
    );
    unawaited(chat.initialize());
  }

  Future<bool> _confirmAgentTool(String toolName) async {
    if (!mounted ||
        !chat.isCurrent ||
        ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    final approved = await showAgentToolConfirmation(context, toolName);
    return mounted && chat.isCurrent && approved;
  }

  Future<bool> _presentDocument(PluginDocumentPayload document) async {
    if (!mounted || !chat.isCurrent || chat.busy) return false;
    setState(() => _document = document);
    return true;
  }

  Future<void> _openWorkbench() async {
    if (_openingWorkbench || !mounted || !chat.isCurrent || chat.busy) return;
    final runtime = widget.runtime;
    if (!runtime.pluginControllerReady) {
      _notice('插件状态尚未就绪，请稍后重试。');
      return;
    }
    setState(() => _openingWorkbench = true);
    try {
      final plugins = runtime.pluginController;
      await plugins.initialize();
      if (!mounted) return;
      final bundle = plugins.installedBundle(workModesBundleId);
      if (bundle == null) {
        _notice('请先在插件中心导入“模式与文档”插件包。');
        return;
      }
      if (!bundle.enabled) {
        _notice('“模式与文档”插件已停用，请启用后再打开。');
        return;
      }
      final prepared = await plugins.prepareLaunch(workModesBundleId);
      if (!mounted) return;
      if (prepared == null || !prepared.ok) {
        _notice(prepared?.failure?.message ?? '当前平台无法运行插件工作台。');
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PluginPageScreen(
            target: prepared.target!,
            plugins: plugins,
            onPresentDocument: _presentDocument,
          ),
        ),
      );
    } catch (_) {
      _notice('文档工作台未打开；请检查插件状态和本机存储。');
    } finally {
      if (mounted) setState(() => _openingWorkbench = false);
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<PrivateAiHostChatConfig> _readHostConfig() =>
      widget.runtime.readOwnAiHostChatConfig(widget.ai.accountId);

  Future<void> _openVoiceCall() async {
    if (!chat.isCurrent || chat.busy) return;
    final runtime = widget.runtime;
    final ai = widget.ai;
    final owner = runtime.connectedAccountId;
    if (owner == null) return;
    final chatRecord = await runtime.readAndroidPrivateAiVault(
      'chat',
      ai.accountId,
    );
    if (!mounted || !chat.isCurrent) return;
    final profileId = chatRecord?['profileId'];
    if (chatRecord == null || profileId is! String) {
      _notice('请先在私聊中读取本人 AI 档案，再设置本机语音通话。');
      return;
    }
    final voiceRecord = await runtime.readAndroidPrivateAiVault(
      'voice-call',
      ai.accountId,
    );
    if (!mounted || !chat.isCurrent) return;
    OfflineVoiceRecordValues? values;
    if (voiceRecord != null) {
      try {
        values = decodeOfflineVoiceRecord(voiceRecord);
      } on FormatException {
        values = null;
      }
    }
    if (values == null) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (setupContext) => OfflineVoiceCallSetupScreen(
            chatRecord: chatRecord,
            savedRecord: voiceRecord,
            session: runtime,
            isCurrent: () => chat.isCurrent,
            onSave: (asr, tts) async {
              if (!chat.isCurrent) return;
              await runtime.writeAndroidPrivateAiVault(
                'voice-call',
                ai.accountId,
                {...encodeOfflineVoiceRecord(asr, tts)},
              );
              if (!chat.isCurrent || !setupContext.mounted) return;
              values = (asr: asr, tts: tts, doubao: null);
              Navigator.of(setupContext).pop();
            },
            onSaveDoubao: (config) async {
              if (!chat.isCurrent) return;
              await runtime.writeAndroidPrivateAiVault(
                'voice-call',
                ai.accountId,
                {...encodeOfflineDoubaoVoiceRecord(config)},
              );
              if (!chat.isCurrent || !setupContext.mounted) return;
              values = (asr: null, tts: null, doubao: config);
              Navigator.of(setupContext).pop();
            },
          ),
        ),
      );
    }
    final direct = values;
    if (direct == null || !mounted || !chat.isCurrent) return;
    final OfflineVoiceCallConfig config;
    try {
      config = OfflineVoiceCallConfig.fromCachedPrivateChat(
        aiId: profileId,
        ownerAccountId: owner,
        record: chatRecord,
        asr: direct.asr,
        tts: direct.tts,
        doubao: direct.doubao,
      );
    } on FormatException {
      _notice('本人 AI 或语音配置不完整，请检查后重试。');
      return;
    }
    final media = voiceCallMediaFor();
    if (media == null) {
      _notice('当前平台不支持本机语音采集。');
      return;
    }
    final host = OfflineVoiceCallHost(config: config);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => OfflineVoiceCallRoute(
          conversationId: ai.displayName,
          aiId: profileId,
          host: host,
          media: media,
          session: runtime,
          isCurrent: () => chat.isCurrent,
          disposeHost: host.dispose,
          playSpeech: runtime.playVoiceBytes,
          stopSpeech: () async => runtime.stopVoiceBytes(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    chat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AndroidPrivateAiScreen(
    chat: chat,
    onOpenVoiceCall: _openVoiceCall,
    onOpenWorkbench: _openWorkbench,
    document: _document,
    onDismissDocument: () => setState(() => _document = null),
    readHostConfig: _readHostConfig,
    offlineQueue: chat.offlineQueueBinding,
  );
}

Future<PrivateAiProfile> _loadProfile(
  ClientRuntime runtime,
  ShellOwnedAi ai,
  String? owner,
  bool Function() isCurrent,
) async {
  final connection = runtime.connection;
  bool canRead() =>
      isCurrent() &&
      runtime.online &&
      identical(runtime.connection, connection);
  if (connection == null || owner == null || !canRead()) {
    throw const FormatException('宿主未连接');
  }
  final identity = await OwnerAiDirectApi(connection).registerOrResolve(
    ai.accountId,
    expectedOwnerAccountId: owner,
    retryAuthentication: false,
  );
  if (!canRead()) throw const FormatException('会话已变更');
  final readiness = OwnerAiReadinessApi(connection);
  final persona = await readiness.readPersona(
    identity,
    retryAuthentication: false,
  );
  if (!canRead()) throw const FormatException('会话已变更');
  final card = persona.value;
  if (card == null) {
    throw const FormatException('人格尚未配置');
  }
  final bindings = await readiness.readBindings(
    identity,
    retryAuthentication: false,
  );
  if (!canRead()) throw const FormatException('会话已变更');
  final chatBinding = bindings.value
      ?.where((row) => row.capability == 'chat')
      .firstOrNull;
  String? endpoint;
  if (chatBinding != null) {
    final provider = await readiness.readProvider(
      identity,
      chatBinding.providerId,
      retryAuthentication: false,
    );
    if (!canRead()) throw const FormatException('会话已变更');
    final candidate = _completionsUrl(provider.value?.baseUrl);
    if (candidate != null && provider.value?.enabled == true) {
      try {
        endpoint = AndroidPrivateModelApi.parseEndpoint(candidate).toString();
      } on FormatException {
        // A valid server base URL is not necessarily a supported phone endpoint.
      }
    }
  }
  final p0 = card.layers['p0']!;
  return (
    profileId: identity.profileId,
    personaName: p0['name'] ?? p0['称呼'] ?? ai.displayName,
    personaText: privateAiPersonaPrompt(card.layers, card.v2),
    personaVersion: card.version,
    model: chatBinding?.model,
    endpoint: endpoint,
  );
}

/// The system persona block the Android direct-chat path sends to the phone's
/// configured model.
///
/// Legacy cards (`v2 == null`) and v2 cards without a voice block keep the
/// exact historical three-line text, byte for byte. When the card has
/// `voice.samples/habits/avoid`, the shared [PersonaPromptAssembler] builds the
/// persona block instead: neutral engine rules, then p0/p1/p2, the voice
/// habits/avoid list and the example conversation.
///
/// The direct path always replies (it never runs the host prediction or judge
/// machinery), so the assembled `reply` is pinned to `always`; `life` and
/// `proactive` never enter this prompt.
String privateAiPersonaPrompt(
  Map<String, Map<String, String>> layers,
  PersonaCardV2? v2,
) {
  String line(String name, Map<String, String> layer) =>
      '$name：${layer.entries.map((entry) => '${entry.key}=${entry.value}').join('；')}';
  final legacy = [
    line('P0 核心', layers['p0']!),
    line('P1 风格', layers['p1']!),
    line('P2 情绪', layers['p2']!),
  ].join('\n');
  final voice = v2?.voice;
  if (voice == null) return legacy;
  return const PersonaPromptAssembler().assemble(
    engineRules: _directEngineRules,
    layers: layers,
    v2: PersonaCardV2(
      voice: voice,
      reply: const PersonaReplyV2(policy: ReplyPolicy.always),
    ),
  );
}

/// The direct path has no host engine-prompt template; keep this block neutral
/// and free of any tone or persona content.
const _directEngineRules = '你是用户本人的 AI 伙伴。请保持下面的人格设定与说话方式，用自然的中文聊天。';

Future<String?> _loadBehavior(
  ClientRuntime runtime,
  String profile,
  bool Function() isCurrent,
) async {
  final connection = runtime.connection;
  bool canRead() =>
      isCurrent() &&
      runtime.online &&
      identical(runtime.connection, connection);
  if (connection == null || !canRead()) return null;
  final results = await Future.wait<Object>([
    OwnerSocialLevelApi(connection).read(profile),
    OwnerReplyPreferencesApi(connection).read(profile),
    OwnerRuleGreetingApi(connection).readSettings(profile),
    OwnerModelProactiveApi(connection).readSettings(profile),
  ]).timeout(const Duration(seconds: 5), onTimeout: () => const []);
  if (!canRead() || results.isEmpty) return null;
  final lines = <String>[];
  if (results[0] case OwnerSocialLevelSnapshot social) {
    lines.add('社交等级：${social.level?.wire ?? '未设置'}');
  }
  if (results[1] case OwnerReplyPreferenceResult(state: final state?)) {
    final length = switch (state.length) {
      OwnerReplyLength.brief => '简短',
      OwnerReplyLength.detailed => '详细',
      null => '默认长度',
    };
    final format = switch (state.format) {
      OwnerReplyFormat.paragraphs => '分段',
      OwnerReplyFormat.bullets => '列表',
      null => '默认排版',
    };
    lines.add('私聊回复偏好：${state.enabled ? '$length · $format' : '关闭'}');
  }
  if (results[2] case GreetingSettingsLoaded(:final state)) {
    lines.add(
      '规则问候：${state.globalBlocked
          ? '被账户级停止'
          : state.enabled
          ? '开启'
          : '关闭'}',
    );
  }
  if (results[3] case ProactiveSettingsLoaded(:final state)) {
    lines.add(
      '模型主动联系：${state.globalBlocked
          ? '被账户级停止'
          : state.enabled
          ? '开启'
          : '关闭'}',
    );
  }
  return lines.isEmpty ? null : lines.join('\n');
}

String? _completionsUrl(String? base) {
  if (base == null || base.trim().isEmpty) return null;
  final trimmed = base.trim().replaceAll(RegExp(r'/+$'), '');
  if (trimmed.endsWith('/chat/completions')) return trimmed;
  return '$trimmed/chat/completions';
}
