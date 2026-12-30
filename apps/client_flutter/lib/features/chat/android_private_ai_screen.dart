import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/android_private_ai_chat_port.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_presence.dart';
import '../plugins/plugin_document.dart';
import 'chat_interactions.dart';
import 'offline_queue_section.dart';

const _profileDisclosure = '需要连接宿主，未登记时会建立档案；不会开启宿主私聊授权。';
const _providerDisclosure =
    '发送时，手机会把当前输入、所选本人 AI 的人格，以及按“上下文轮数”设置选取的本机私聊历史直接发往所填的模型服务，不含群聊或与他人的消息。'
    '宿主离线也能直连；本机不运行大模型，仍需网络访问模型服务。';

String _providerDisclosureFor(AndroidPrivateAiChatPort chat) =>
    chat.localConfigured
    ? '发送时，当前输入、所选本人 AI 的人格与按“上下文轮数”设置选取的本机私聊历史只在手机内置 llama.cpp 中处理，不发送到远程模型服务。'
    : _providerDisclosure;

/// 当前上下文轮数设定的用户可读摘要（与“上下文轮数”设置页一致）。
String _contextTurnsSummary(AndroidPrivateAiChatPort chat) =>
    chat.contextTurns == 0
    ? '不限制（发送本机保存的全部可用历史，仍受模型协议上限约束）'
    : '最近 ${chat.contextTurns} 轮';
const _retentionDisclosure =
    '本机总共保留最近 48 轮记录；超出后，较早的仅本机记录会移除，不会移除待同步记录。'
    '待同步满 48 轮会暂停发送，直至完成上传。开启同步即同意上传当前仅本机记录。';
const _sessionExpired = '会话已失效';
const _sessionRecovery = '已隐藏私聊记录和输入，请返回后重新进入。';

String? _nonEmpty(String? value) =>
    value?.trim().isNotEmpty == true ? value : null;

String _personaLabel(AndroidPrivateAiChatPort chat) {
  if (_nonEmpty(chat.personaText) == null) return '未加载';
  final name = _nonEmpty(chat.personaName) ?? '未命名';
  final version = chat.personaVersion;
  return version == null ? name : '$name · 版本 $version';
}

String _syncSummary(
  AndroidPrivateAiChatPort chat,
  List<PrivateAiExchange> exchanges,
) {
  final synced = exchanges.where((turn) => turn.seq != null).length;
  return '同步${chat.syncEnabled ? '已开启' : '已关闭'}'
      ' · 已同步 $synced 轮 · 仅本机 ${exchanges.length - synced} 轮';
}

/// Presentation only. The Android route owns initialization and disposal of
/// [chat]. No host/model requests are made merely by opening this screen.
class AndroidPrivateAiScreen extends StatelessWidget {
  const AndroidPrivateAiScreen({
    super.key,
    required this.chat,
    this.onOpenVoiceCall,
    this.onOpenWorkbench,
    this.onOpenDshAssistant,
    this.document,
    this.onDismissDocument,
    this.readHostConfig,
    this.offlineQueue,
  });

  final AndroidPrivateAiChatPort chat;
  final VoidCallback? onOpenVoiceCall;
  final VoidCallback? onOpenWorkbench;
  final Future<void> Function(BuildContext context)? onOpenDshAssistant;

  /// Encrypted local pending queue for messages the host could not take.
  /// Null keeps older callers source-compatible and hides the section.
  final OfflineQueueBinding? offlineQueue;

  /// Ephemeral preview handed back by the plugin page for this chat session.
  /// It is intentionally not persisted in the private-chat exchange record.
  final PluginDocumentPayload? document;
  final VoidCallback? onDismissDocument;

  /// Read-only host provider projection for the local direct-chat settings.
  /// Null keeps older callers source-compatible; production always wires it.
  final Future<PrivateAiHostChatConfig> Function()? readHostConfig;

  @override
  Widget build(BuildContext context) => _PrivateAiSession(
    key: ObjectKey(chat),
    chat: chat,
    onOpenVoiceCall: onOpenVoiceCall,
    onOpenWorkbench: onOpenWorkbench,
    onOpenDshAssistant: onOpenDshAssistant,
    document: document,
    onDismissDocument: onDismissDocument,
    readHostConfig: readHostConfig,
    offlineQueue: offlineQueue,
  );
}

enum _ChatMenu { welcome, model, streaming, persona, sync, context }

class _PrivateAiSession extends StatefulWidget {
  const _PrivateAiSession({
    super.key,
    required this.chat,
    this.onOpenVoiceCall,
    this.onOpenWorkbench,
    this.onOpenDshAssistant,
    this.document,
    this.onDismissDocument,
    this.readHostConfig,
    this.offlineQueue,
  });

  final AndroidPrivateAiChatPort chat;
  final VoidCallback? onOpenVoiceCall;
  final VoidCallback? onOpenWorkbench;
  final Future<void> Function(BuildContext context)? onOpenDshAssistant;
  final PluginDocumentPayload? document;
  final VoidCallback? onDismissDocument;
  final Future<PrivateAiHostChatConfig> Function()? readHostConfig;
  final OfflineQueueBinding? offlineQueue;

  @override
  State<_PrivateAiSession> createState() => _PrivateAiSessionState();
}

class _PrivateAiSessionState extends State<_PrivateAiSession> {
  final _draft = TextEditingController();
  final _history = ScrollController();
  var _invalidated = false;
  var _running = false;
  var _openingDsh = false;
  bool _switchingMode = false;
  bool _nextTurnUsesNewMode = false;
  String? _localNotice;
  DialogRoute<void>? _dialog;

  AndroidPrivateAiChatPort get _chat => widget.chat;
  bool get _current => mounted && !_invalidated && _chat.isCurrent;
  bool get _working => _running || _chat.busy;
  bool get _canReadProfile =>
      _current && _chat.initialized && _chat.online && !_working;
  bool get _canSend => _current && !_openingDsh && _blockReason == null;

  bool get _pendingAtLimit => _chat.hostPendingCount >= 48;

  String? get _blockReason {
    if (_working) return '正在处理，请稍候';
    if (!_chat.initialized) return '本机私聊数据尚未读取';
    if (_pendingAtLimit) return '本机待同步记录已满（约 48 轮），请先开启同步并同步';
    if (_nonEmpty(_chat.personaText) == null) return '请先读取本人 AI 的人格';
    if (!_chat.localConfigured &&
        (_nonEmpty(_chat.endpoint) == null ||
            _nonEmpty(_chat.model) == null ||
            !_chat.keyConfigured)) {
      return '请先设置模型、地址与本机密钥';
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _invalidated = !_chat.isCurrent;
    _chat.addListener(_chatChanged);
  }

  void _chatChanged() {
    if (_chat.pendingUserText == null) _nextTurnUsesNewMode = false;
    if (!_chat.isCurrent && !_invalidated) {
      _invalidated = true;
      _draft.clear();
    }
    // Follow a growing streamed answer only while the reader is already at the
    // newest edge; scrolling back to read history is never yanked away.
    final position = _history.hasClients ? _history.position : null;
    final follow =
        !_switchingMode &&
        _chat.pendingUserText != null &&
        position != null &&
        position.maxScrollExtent - position.pixels < 160;
    setState(() {});
    if (follow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current && _history.hasClients) {
          _history.jumpTo(_history.position.maxScrollExtent);
        }
      });
    }
  }

  @override
  void dispose() {
    _chat.removeListener(_chatChanged);
    _draft.dispose();
    _history.dispose();
    final dialog = _dialog;
    if (dialog != null) {
      // The route is pinned to this exact port even if a parent swaps ports.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
      });
    }
    super.dispose();
  }

  Future<void> _run(
    Future<bool> Function() action, {
    required String fallback,
    String? unsent,
  }) async {
    setState(() {
      _running = true;
      _localNotice = null;
    });
    var accepted = false;
    try {
      accepted = await action();
    } catch (_) {
      // The port normally returns a sanitized notice. Never expose exception
      // payloads in a screen that handles credentials and private text.
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      if (_current && !accepted && _chat.notice == null) {
        _localNotice = fallback;
      }
    });
    if (unsent == null || !_current) return;
    if (!accepted) {
      // A send that did not complete puts its text back, unless something
      // new was typed meanwhile.
      if (_draft.text.isEmpty) {
        _draft.value = TextEditingValue(
          text: unsent,
          selection: TextSelection.collapsed(offset: unsent.length),
        );
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current && _history.hasClients) {
        _history.jumpTo(_history.position.maxScrollExtent);
      }
    });
  }

  Future<void> _send() async {
    final unsent = _draft.text;
    final text = unsent.trim();
    if (!_canSend ||
        text.isEmpty ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    // Empty the draft as the send starts, so nothing typed later can extend
    // the text being sent.
    _draft.clear();
    await _run(
      () => _chat.send(text),
      fallback: '未完成发送，草稿仍在。请检查模型服务的网络后重试。',
      unsent: unsent,
    );
  }

  Future<void> _openDsh() async {
    if (_openingDsh ||
        !_current ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final open = widget.onOpenDshAssistant;
    if (open == null) {
      showDshUnavailable(context);
      return;
    }
    setState(() => _openingDsh = true);
    try {
      await open(context);
    } catch (_) {
      if (mounted && _current && ModalRoute.of(context)?.isCurrent != false) {
        showDshUnavailable(context);
      }
    } finally {
      if (mounted) setState(() => _openingDsh = false);
    }
  }

  void _selectMode(PrivateAiChatMode mode) {
    if (_openingDsh || !_current) return;
    final generating = _chat.pendingUserText != null;
    final before = _chat.mode;
    _switchingMode = true;
    final bool accepted;
    try {
      accepted = _chat.setMode(mode);
    } finally {
      _switchingMode = false;
    }
    if (!mounted) return;
    setState(() {
      if (accepted) {
        _localNotice = null;
        _nextTurnUsesNewMode = generating && mode != before;
      } else if (_chat.notice == null) {
        _localNotice = '请先安装并启用模式与文档插件。';
      }
    });
  }

  Future<void> _readProfile() async {
    if (!_canReadProfile) return;
    await _run(_chat.loadHostProfile, fallback: '档案未读取，请检查宿主连接后重试。');
  }

  Future<void> _select(_ChatMenu item) async {
    if (!_current ||
        _dialog != null ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    if ((item == _ChatMenu.model ||
            item == _ChatMenu.streaming ||
            item == _ChatMenu.sync) &&
        (!_chat.initialized || _working)) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => ListenableBuilder(
        listenable: _chat,
        builder: (context, _) {
          if (!_current) {
            return AlertDialog(
              scrollable: true,
              title: const Text(_sessionExpired),
              content: const Text(_sessionRecovery),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('关闭'),
                ),
              ],
            );
          }
          return switch (item) {
            _ChatMenu.welcome => _welcomeDialog(context),
            _ChatMenu.model => _ModelSettings(
              chat: _chat,
              isCurrent: () => _current,
              readHostConfig: widget.readHostConfig,
            ),
            _ChatMenu.streaming => _StreamingSettings(
              chat: _chat,
              isCurrent: () => _current,
            ),
            _ChatMenu.persona => _personaDialog(context),
            _ChatMenu.sync => _SyncSettings(
              chat: _chat,
              isCurrent: () => _current,
            ),
            _ChatMenu.context => _ContextTurnsSettings(
              chat: _chat,
              isCurrent: () => _current,
            ),
          };
        },
      ),
    );
    _dialog = route;
    try {
      await Navigator.of(context).push(route);
    } finally {
      if (identical(_dialog, route)) _dialog = null;
    }
  }

  Widget _welcomeDialog(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('欢迎使用私聊我的 AI'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('这是 Android 专属的本人 AI 私聊：只与你自己已登记的 AI 对话，不进入群聊，也不会发给其他人。'),
          const SizedBox(height: 8),
          Text(_providerDisclosureFor(_chat)),
          const SizedBox(height: 8),
          Text('当前上下文轮数：${_contextTurnsSummary(_chat)}。'),
          const SizedBox(height: 8),
          const Text(
            'API 密钥只在本机加密保存。本机保留最近 48 轮；仅本机记录超额时移除较早项，待同步记录不会自动移除。开启同步即同意上传当前对话记录，不含密钥。',
          ),
          const SizedBox(height: 8),
          const Text(_profileDisclosure),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('知道了'),
        ),
      ],
    );
  }

  Widget _personaDialog(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: const Text('当前人格'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '人格：${_personaLabel(_chat)}',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Text(_nonEmpty(_chat.personaText) ?? '还没有可用于私聊的人格。'),
          if (_chat.behaviorSnapshot case final String snapshot) ...[
            const SizedBox(height: 16),
            Text(
              '宿主活人感设置 · 上次读取',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Text(snapshot),
            const Text('本机直连不运行宿主的问候或主动联系。'),
          ],
          const SizedBox(height: 16),
          const Text('修改人格或活人感设置，请返回“我的 AI”并连接宿主。'),
          const SizedBox(height: 8),
          const Text(_profileDisclosure),
          if (!_chat.online) const Text('宿主离线，暂时无法读取。'),
          if (_chat.notice case final String notice) _Notice(notice),
          TextButton.icon(
            key: const Key('private-ai-refresh-profile'),
            onPressed: _canReadProfile ? _readProfile : null,
            icon: const Icon(Icons.refresh),
            label: const Text('读取宿主档案'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final showPrivate = _current;
    final title = AppBar(
      titleSpacing: 0,
      title: Row(
        children: [
          if (showPrivate)
            IconButton(
              key: const Key('private-ai-profile-avatar'),
              tooltip: '查看伙伴人格',
              padding: EdgeInsets.zero,
              icon: JyAvatar(
                label: _chat.aiName,
                size: 38,
                kind: JyAvatarKind.ai,
              ),
              onPressed: () => _select(_ChatMenu.persona),
            ),
          const Expanded(
            child: Text(
              '私聊我的 AI',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      actions: [
        if (showPrivate && widget.onOpenVoiceCall != null)
          IconButton(
            key: const Key('private-ai-voice-call'),
            tooltip: '本机语音通话',
            onPressed: _working ? null : widget.onOpenVoiceCall,
            icon: const Icon(Icons.call_outlined),
          ),
        if (showPrivate)
          PopupMenuButton<_ChatMenu>(
            key: const Key('private-ai-menu'),
            tooltip: '私聊设置',
            onSelected: _select,
            itemBuilder: (context) => [
              const PopupMenuItem(
                key: Key('private-ai-welcome'),
                value: _ChatMenu.welcome,
                child: Text('欢迎与说明'),
              ),
              PopupMenuItem(
                key: const Key('private-ai-model-settings'),
                value: _ChatMenu.model,
                enabled: _chat.initialized && !_working,
                child: const Text('模型设置'),
              ),
              PopupMenuItem(
                key: const Key('private-ai-streaming-settings'),
                value: _ChatMenu.streaming,
                enabled: _chat.initialized && !_working,
                child: const Text('流式回答'),
              ),
              const PopupMenuItem(
                key: Key('private-ai-persona'),
                value: _ChatMenu.persona,
                child: Text('查看人格'),
              ),
              PopupMenuItem(
                key: const Key('private-ai-sync-settings'),
                value: _ChatMenu.sync,
                enabled: _chat.initialized && !_working,
                child: const Text('会话同步'),
              ),
              PopupMenuItem(
                key: const Key('private-ai-context-turns'),
                value: _ChatMenu.context,
                enabled: _chat.initialized && !_working,
                child: const Text('上下文轮数'),
              ),
            ],
          ),
      ],
    );
    if (!showPrivate) {
      return Scaffold(
        appBar: title,
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              '$_sessionExpired。$_sessionRecovery',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final exchanges = _chat.exchanges;
    final pending = _chat.hostPendingCount;
    final notice =
        _chat.notice ??
        _localNotice ??
        (_nextTurnUsesNewMode && _chat.pendingUserText != null
            ? '下一条生效。当前回复仍使用发送时的模式。'
            : null);
    final theme = Theme.of(context);
    final name = _nonEmpty(_chat.aiName) ?? '我的 AI';
    final model = _chat.localConfigured
        ? '手机本机模型'
        : _nonEmpty(_chat.model) ?? '未配置';
    final persona = _personaLabel(_chat);
    final reason = _blockReason;
    final chatView = Scaffold(
      appBar: title,
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compact = constraints.maxHeight < 300;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ColoredBox(
                      color: theme.colorScheme.surfaceContainerLow,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        // Stacked so each value gets the full width and can
                        // wrap on a narrow screen or with large text.
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _SummaryText(
                              '模型：$model',
                              maxLines: compact ? 1 : 2,
                            ),
                            const SizedBox(height: 2),
                            _SummaryText(
                              '人格：$persona',
                              maxLines: compact ? 1 : 2,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_working)
                      const LinearProgressIndicator(semanticsLabel: '正在处理私聊请求'),
                    Expanded(
                      child: ListView(
                        controller: _history,
                        padding: const EdgeInsets.all(16),
                        children: [
                          Text(name, style: theme.textTheme.titleMedium),
                          const SizedBox(height: 4),
                          Text(
                            '${_chat.online ? '宿主在线' : '宿主离线'} · '
                            '${_chat.keyConfigured
                                ? '已保存本机密钥'
                                : _chat.localConfigured
                                ? '本机模型无需 API 密钥'
                                : '未保存本机密钥'}',
                            style: theme.textTheme.bodySmall,
                          ),
                          Text(
                            _syncSummary(_chat, exchanges),
                            style: theme.textTheme.bodySmall,
                          ),
                          if (widget.offlineQueue != null)
                            OfflineQueueSection(
                              key: const Key('offline-queue-mount'),
                              binding: widget.offlineQueue!,
                            ),
                          if (pending > 0)
                            Text(
                              '本机待同步 $pending 轮（上限约 48）；达到上限后会暂停发送，不会丢失记录。',
                              style: theme.textTheme.bodySmall,
                            ),
                          if (_chat.lastContextNotice
                              case final String contextNotice)
                            Text(
                              contextNotice,
                              key: const Key('private-ai-context-notice'),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          if (exchanges.isEmpty ||
                              reason != null && !_working) ...[
                            const SizedBox(height: 16),
                            Text(
                              reason ?? '还没有私聊记录',
                              style: theme.textTheme.titleSmall,
                            ),
                            const SizedBox(height: 8),
                            Text(_providerDisclosureFor(_chat)),
                            if (_chat.initialized &&
                                _nonEmpty(_chat.personaText) == null) ...[
                              const SizedBox(height: 8),
                              const Text(_profileDisclosure),
                              if (!_chat.online) const Text('宿主离线，暂时无法读取。'),
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: OutlinedButton.icon(
                                  key: const Key('private-ai-load-profile'),
                                  onPressed: _canReadProfile
                                      ? _readProfile
                                      : null,
                                  icon: const Icon(Icons.sync),
                                  label: const Text('读取宿主档案'),
                                ),
                              ),
                            ] else if (_chat.initialized &&
                                !_chat.localConfigured &&
                                !_chat.keyConfigured) ...[
                              const SizedBox(height: 8),
                              Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: FilledButton(
                                  onPressed: _working
                                      ? null
                                      : () => _select(_ChatMenu.model),
                                  child: const Text('设置模型与密钥'),
                                ),
                              ),
                            ],
                          ],
                          if (exchanges.isNotEmpty) const SizedBox(height: 16),
                          for (var index = 0; index < exchanges.length; index++)
                            _ExchangeView(
                              aiName: name,
                              turn: exchanges[index],
                              localOnly: _chat.localOnlyAt(index),
                            ),
                          if (_chat.pendingUserText case final String pending)
                            _PendingExchangeView(
                              aiName: name,
                              user: pending,
                              assistant: _chat.pendingAssistantText,
                              streaming: _chat.streamEnabled,
                            ),
                          if (widget.document
                              case final PluginDocumentPayload document)
                            _LocalDocumentCard(
                              document: document,
                              onDismiss: widget.onDismissDocument,
                            ),
                        ],
                      ),
                    ),
                    if (notice != null && notice.isNotEmpty)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: compact ? 44 : 96,
                        ),
                        child: SingleChildScrollView(
                          child: _Notice(
                            notice,
                            isError:
                                _chat.notice == null && _localNotice != null,
                          ),
                        ),
                      ),
                    // A Material rather than a plain box, so the hint's ink
                    // response is painted on this surface instead of under it.
                    Material(
                      color: theme.colorScheme.surfaceContainerLow,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _ComposerHint(
                              reason ??
                                  (_chat.localConfigured
                                      ? '本机 llama.cpp · 不发送到远程模型服务'
                                      : '直连模型服务 · 不在本机运行大模型'),
                              maxLines: compact ? 1 : 2,
                            ),
                            const SizedBox(height: 4),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  ChatIntentSwitch(
                                    opening: _openingDsh,
                                    onOpen: () => unawaited(_openDsh()),
                                  ),
                                  const SizedBox(width: 8),
                                  _ModeCapsule(
                                    mode: _chat.mode,
                                    onSelected: _current ? _selectMode : null,
                                  ),
                                  if (widget.onOpenWorkbench != null)
                                    TextButton.icon(
                                      key: const Key('private-ai-workbench'),
                                      onPressed: _working
                                          ? null
                                          : widget.onOpenWorkbench,
                                      icon: const Icon(
                                        Icons.description_outlined,
                                        size: 18,
                                      ),
                                      label: const Text('文档'),
                                    ),
                                ],
                              ),
                            ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Expanded(
                                  child: TextField(
                                    key: const Key('private-ai-draft'),
                                    controller: _draft,
                                    enabled:
                                        _chat.initialized &&
                                        !_working &&
                                        !_openingDsh,
                                    minLines: 1,
                                    maxLines: compact ? 2 : 4,
                                    decoration: const InputDecoration(
                                      labelText: '输入私聊消息',
                                      border: OutlineInputBorder(),
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                ValueListenableBuilder<TextEditingValue>(
                                  valueListenable: _draft,
                                  builder: (context, value, _) =>
                                      IconButton.filled(
                                        key: const Key('private-ai-send'),
                                        tooltip: '发送给模型',
                                        icon: const Icon(Icons.send_outlined),
                                        onPressed:
                                            _canSend &&
                                                value.text.trim().isNotEmpty
                                            ? _send
                                            : null,
                                      ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    return ChatWorkspaceGuard(opening: _openingDsh, child: chatView);
  }
}

class _ModeCapsule extends StatelessWidget {
  const _ModeCapsule({required this.mode, required this.onSelected});

  final PrivateAiChatMode mode;
  final ValueChanged<PrivateAiChatMode>? onSelected;

  static String _label(PrivateAiChatMode value) => switch (value) {
    PrivateAiChatMode.chat => '对话模式',
    PrivateAiChatMode.work => '工作模式',
    PrivateAiChatMode.development => '开发模式',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = onSelected != null;
    return PopupMenuButton<PrivateAiChatMode>(
      key: const Key('private-ai-mode-selector'),
      tooltip: '切换会话模式',
      enabled: enabled,
      onSelected: onSelected,
      itemBuilder: (context) => [
        for (final value in PrivateAiChatMode.values)
          CheckedPopupMenuItem<PrivateAiChatMode>(
            key: ValueKey('private-ai-mode-${value.name}'),
            value: value,
            checked: value == mode,
            child: Text(_label(value)),
          ),
      ],
      child: Semantics(
        button: true,
        enabled: enabled,
        label: '当前模式：${_label(mode)}',
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 8, 6),
          decoration: ShapeDecoration(
            shape: StadiumBorder(
              side: BorderSide(color: theme.colorScheme.outline),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _label(mode),
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.expand_more,
                size: 18,
                color: theme.colorScheme.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A bounded, plain-text preview of a document produced by the plugin page.
///
/// It is deliberately not an exchange row and never enters the private-chat
/// record; closing it or leaving the session discards it.
class _LocalDocumentCard extends StatefulWidget {
  const _LocalDocumentCard({required this.document, required this.onDismiss});

  final PluginDocumentPayload document;
  final VoidCallback? onDismiss;

  @override
  State<_LocalDocumentCard> createState() => _LocalDocumentCardState();
}

class _LocalDocumentCardState extends State<_LocalDocumentCard> {
  static const _collapsedLines = 6;
  var _expanded = false;

  String get _format => switch (widget.document.mime) {
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
      'Word',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' =>
      'Excel',
    'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
      'PowerPoint',
    _ => '文档',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final document = widget.document;
    final limit = _expanded
        ? document.previewLines.length
        : (_collapsedLines < document.previewLines.length
              ? _collapsedLines
              : document.previewLines.length);
    final hidden = document.previewLines.length - limit;
    return Card(
      key: const Key('private-ai-document-preview'),
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      margin: const EdgeInsets.only(top: 16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 4, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.description_outlined, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    document.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  key: const Key('private-ai-document-dismiss'),
                  tooltip: '关闭本次预览',
                  onPressed: widget.onDismiss,
                  icon: const Icon(Icons.close, size: 20),
                ),
              ],
            ),
            Text(
              _format,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 8),
            Text(document.previewTitle, style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '本机会话预览 · 未写入聊天记录',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            for (final line in document.previewLines.take(limit))
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(line, style: theme.textTheme.bodyMedium),
              ),
            if (hidden > 0)
              TextButton(
                key: const Key('private-ai-document-expand'),
                onPressed: () => setState(() => _expanded = true),
                child: Text('展开其余 $hidden 行'),
              ),
            if (_expanded && document.previewLines.length > _collapsedLines)
              TextButton(
                onPressed: () => setState(() => _expanded = false),
                child: const Text('收起预览'),
              ),
          ],
        ),
      ),
    );
  }
}

class _SummaryText extends StatelessWidget {
  const _SummaryText(this.value, {this.maxLines = 2});

  final String value;
  final int maxLines;

  @override
  Widget build(BuildContext context) => Text(
    value,
    style: Theme.of(context).textTheme.labelLarge,
    maxLines: maxLines,
    overflow: TextOverflow.ellipsis,
  );
}

/// The line above the composer. A long reason for a disabled send expands in
/// place instead of staying cut off on a narrow screen or with large text.
class _ComposerHint extends StatefulWidget {
  const _ComposerHint(this.text, {required this.maxLines});

  final String text;
  final int maxLines;

  @override
  State<_ComposerHint> createState() => _ComposerHintState();
}

class _ComposerHintState extends State<_ComposerHint> {
  var _expanded = false;

  @override
  void didUpdateWidget(_ComposerHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall;
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: widget.maxLines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final truncated = painter.didExceedMaxLines;
        painter.dispose();
        final text = Text(
          widget.text,
          key: const Key('private-ai-composer-hint'),
          style: style,
          maxLines: _expanded ? null : widget.maxLines,
          overflow: _expanded ? null : TextOverflow.ellipsis,
        );
        if (!truncated && !_expanded) return text;
        return Semantics(
          button: true,
          expanded: _expanded,
          child: InkWell(
            key: const Key('private-ai-composer-hint-toggle'),
            onTap: () => setState(() => _expanded = !_expanded),
            // A full-size touch target, even for one short line of text.
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: kMinInteractiveDimension,
              ),
              child: Row(
                children: [
                  Expanded(child: text),
                  Icon(
                    _expanded ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    semanticLabel: _expanded ? '收起' : '展开全文',
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ExchangeView extends StatelessWidget {
  const _ExchangeView({
    required this.aiName,
    required this.turn,
    this.localOnly = false,
  });

  final String aiName;
  final PrivateAiExchange turn;
  final bool localOnly;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _messageBubble(context, '你', turn.user, sent: true),
          const SizedBox(height: 8),
          _messageBubble(context, aiName, turn.assistant, sent: false),
          const SizedBox(height: 4),
          Text(
            turn.seq != null
                ? '已同步 #${turn.seq}'
                : localOnly
                ? '仅本机（不自动上传）'
                : '待同步（仅本机）',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

Widget _messageBubble(
  BuildContext context,
  String speaker,
  String text, {
  required bool sent,
}) {
  final theme = Theme.of(context);
  final colors = JyPalette.of(context);
  return Align(
    alignment: sent
        ? AlignmentDirectional.centerEnd
        : AlignmentDirectional.centerStart,
    child: ChatBubbleFeedback(
      child: Container(
        margin: EdgeInsetsDirectional.only(
          start: sent ? 32 : 0,
          end: sent ? 0 : 32,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: sent ? colors.signalSoft : colors.slab,
          borderRadius: BorderRadiusDirectional.only(
            topStart: const Radius.circular(18),
            topEnd: const Radius.circular(18),
            bottomStart: Radius.circular(sent ? 18 : 5),
            bottomEnd: Radius.circular(sent ? 5 : 18),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              speaker,
              style: theme.textTheme.labelMedium?.copyWith(
                color: sent ? colors.onSignalSoft : colors.text2,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              text,
              style: theme.textTheme.bodyLarge?.copyWith(
                color: sent ? colors.onSignalSoft : colors.text1,
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// The in-flight turn: the user's text appears immediately and the assistant
/// bubble fills in as deltas arrive. Nothing here is a persisted exchange yet,
/// so it deliberately has no "待同步" receipt line.
class _PendingExchangeView extends StatelessWidget {
  const _PendingExchangeView({
    required this.aiName,
    required this.user,
    required this.assistant,
    required this.streaming,
  });

  final String aiName;
  final String user;
  final String assistant;
  final bool streaming;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final waiting = streaming ? '正在生成回答…' : '正在等待模型回复…';
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _messageBubble(context, '你', user, sent: true),
          const SizedBox(height: 8),
          _messageBubble(
            context,
            aiName,
            assistant.isEmpty ? waiting : assistant,
            sent: false,
          ),
          const SizedBox(height: 4),
          Text(
            streaming ? '流式回答中，完成后才保存到本机' : '等待完整回答后才保存到本机',
            key: const Key('private-ai-pending-hint'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 流式回答开关：只影响这台手机直连模型的显示方式，不改变发送内容、
/// 密钥或同步授权。默认关闭，保持原来的整段返回行为。
class _StreamingSettings extends StatefulWidget {
  const _StreamingSettings({required this.chat, required this.isCurrent});

  final AndroidPrivateAiChatPort chat;
  final bool Function() isCurrent;

  @override
  State<_StreamingSettings> createState() => _StreamingSettingsState();
}

class _StreamingSettingsState extends State<_StreamingSettings> {
  var _working = false;

  Future<void> _set(bool enabled) async {
    if (_working || !widget.isCurrent() || widget.chat.busy) return;
    setState(() => _working = true);
    try {
      await widget.chat.setStreamEnabled(enabled);
    } catch (_) {
      // The port keeps the previous value and exposes a sanitized notice.
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chat = widget.chat;
    final enabled = widget.isCurrent() && !chat.busy && !_working;
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      title: const Text('流式回答'),
      content: SizedBox(
        width: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('打开后，AI 回答会边生成边显示，第一句通常更早出现；关闭则等整段生成完成后一次显示。'),
            const SizedBox(height: 8),
            const Text(
              '两种方式发送的内容完全相同，答案完整生成并通过校验后才保存到本机；网络或模型异常时仍按原样提示，不会留下半截回答。',
            ),
            const SizedBox(height: 8),
            Text(
              chat.localConfigured
                  ? '当前是手机本机模型，回答会在生成后一次显示。'
                  : '默认关闭。只影响这台手机上的私聊显示方式，不影响模型、密钥或会话同步。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            SwitchListTile(
              key: const Key('private-ai-streaming-switch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('AI 流式回答'),
              subtitle: Text(chat.streamEnabled ? '已开启：边生成边显示' : '已关闭：整段返回'),
              value: chat.streamEnabled,
              onChanged: enabled ? _set : null,
            ),
            if (chat.notice case final String notice) ...[
              const SizedBox(height: 8),
              _Notice(notice),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice(this.message, {this.isError = false});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      child: ColoredBox(
        color: isError ? colors.errorContainer : colors.secondaryContainer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(
            message,
            style: theme.textTheme.bodySmall?.copyWith(
              color: isError
                  ? colors.onErrorContainer
                  : colors.onSecondaryContainer,
            ),
          ),
        ),
      ),
    );
  }
}

class _ModelSettings extends StatefulWidget {
  const _ModelSettings({
    required this.chat,
    required this.isCurrent,
    this.readHostConfig,
  });

  final AndroidPrivateAiChatPort chat;
  final bool Function() isCurrent;
  final Future<PrivateAiHostChatConfig> Function()? readHostConfig;

  @override
  State<_ModelSettings> createState() => _ModelSettingsState();
}

class _ModelSettingsState extends State<_ModelSettings> {
  late final _url = TextEditingController(text: widget.chat.endpoint ?? '');
  late final _model = TextEditingController(text: widget.chat.model ?? '');
  final _key = TextEditingController();
  var _saving = false;
  String? _urlError, _modelError, _error;
  PrivateAiHostChatConfig? _hostConfig;
  String? _hostError;
  var _hostLoading = false;

  bool get _editable =>
      widget.isCurrent() &&
      widget.chat.initialized &&
      !widget.chat.busy &&
      !_saving;

  @override
  void initState() {
    super.initState();
    if (widget.readHostConfig != null) unawaited(_loadHostConfig());
  }

  Future<void> _loadHostConfig() async {
    final read = widget.readHostConfig;
    if (read == null) return;
    if (mounted) {
      setState(() {
        _hostLoading = true;
        _hostError = null;
      });
    }
    try {
      final config = await read();
      if (!mounted) return;
      setState(() {
        _hostConfig = config;
        _hostLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _hostError = '读取宿主模型配置失败，请检查宿主连接后重试。';
        _hostLoading = false;
      });
    }
  }

  /// Read-only host projection. The local form below stays the only place a
  /// key or an editable address lives; no host credential is ever displayed.
  Widget _hostConfigSection(BuildContext context) {
    if (widget.readHostConfig == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final config = _hostConfig;
    final error = _hostError;
    final warningStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.error,
    );
    final Widget body;
    if (_hostLoading) {
      body = const Text('正在读取宿主模型配置…');
    } else if (error != null) {
      body = Text(
        error,
        key: const Key('private-ai-host-config-error'),
        style: warningStyle,
      );
    } else if (config == null) {
      body = const Text('尚未读取宿主模型配置。');
    } else if (!config.isConfigured) {
      final notice = config.notice ?? '宿主模型配置不可用。';
      body = Text(
        config.status == PrivateAiHostChatStatus.unavailable
            ? '读取失败：$notice'
            : notice,
        key: const Key('private-ai-host-config-error'),
        style: config.status == PrivateAiHostChatStatus.unavailable
            ? warningStyle
            : null,
      );
    } else {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('宿主 Provider：${config.providerName}'),
          const SizedBox(height: 2),
          Text('宿主模型：${config.model}'),
          const SizedBox(height: 2),
          Text('宿主 API 地址：${config.baseUrl}'),
          if (config.phoneDirectHint case final hint?) ...[
            const SizedBox(height: 4),
            Text(
              hint,
              key: const Key('private-ai-host-http-hint'),
              style: warningStyle,
            ),
          ],
        ],
      );
    }
    return Container(
      key: const Key('private-ai-host-config'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('宿主模型配置（只读）', style: theme.textTheme.titleSmall),
              ),
              IconButton(
                key: const Key('private-ai-host-config-refresh'),
                tooltip: '重新读取宿主配置',
                visualDensity: VisualDensity.compact,
                onPressed: _hostLoading ? null : _loadHostConfig,
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ],
          ),
          body,
          if (config?.isConfigured == true) ...[
            const SizedBox(height: 4),
            Text(
              '这里只回显宿主配置，不会自动填入或保存到手机；下方仍使用本机填写的地址与密钥。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  void dispose() {
    _url.dispose();
    _model.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_editable || ModalRoute.of(context)?.isCurrent == false) return;
    final endpoint = _url.text.trim();
    final model = _model.text.trim();
    final key = _key.text;
    final uri = Uri.tryParse(endpoint);
    final validUrl =
        uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        !uri.authority.contains('@') &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.path.endsWith('/chat/completions') &&
        !RegExp(r'\s').hasMatch(endpoint);
    setState(() {
      _error = null;
      _urlError = validUrl
          ? null
          : '请填以 /chat/completions 结尾的完整 HTTPS 地址。不能含账号、查询参数或片段。';
      _modelError = model.isNotEmpty ? null : '请输入模型名称。';
      _saving = validUrl && model.isNotEmpty;
    });
    if (!_saving) return;
    var saved = false;
    try {
      // Only the control layer knows whether a saved key belongs to this URL.
      saved = await widget.chat.configure(
        endpoint: endpoint,
        model: model,
        apiKey: key.isEmpty ? null : key,
      );
    } catch (_) {
      // Do not expose exception details or the credential in error text.
    }
    if (!mounted || !widget.isCurrent()) return;
    if (saved && ModalRoute.of(context)?.isCurrent != false) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _saving = false;
      _error = widget.chat.notice ?? '未保存模型设置，请检查后重试。';
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      scrollable: true,
      title: const Text('模型设置'),
      content: SizedBox(
        width: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _hostConfigSection(context),
            const Text(_providerDisclosure),
            const SizedBox(height: 16),
            TextField(
              key: const Key('private-ai-endpoint'),
              controller: _url,
              enabled: _editable,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: 'HTTPS 对话接口地址',
                hintText: 'https://示例/v1/chat/completions',
                helperText: '完整地址，以 /chat/completions 结尾',
                helperMaxLines: 3,
                errorText: _urlError,
                errorMaxLines: 4,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('private-ai-model'),
              controller: _model,
              enabled: _editable,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: '模型名称',
                errorText: _modelError,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('private-ai-api-key'),
              controller: _key,
              enabled: _editable,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              keyboardType: TextInputType.visiblePassword,
              decoration: const InputDecoration(
                labelText: 'API 密钥',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              widget.chat.keyConfigured
                  ? '密钥已加密保存在本机。地址不变时留空可沿用，更换地址须重新输入。'
                  : '请在手机上输入密钥，只在本机加密保存；不沿用宿主密钥，也不上传到宿主。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_error case final String error) ...[
              const SizedBox(height: 8),
              _Notice(error, isError: true),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('private-ai-configure'),
          onPressed: _editable ? _save : null,
          child: Text(_saving ? '正在保存…' : '确认并保存'),
        ),
      ],
    ),
  );
}

class _SyncSettings extends StatefulWidget {
  const _SyncSettings({required this.chat, required this.isCurrent});

  final AndroidPrivateAiChatPort chat;
  final bool Function() isCurrent;

  @override
  State<_SyncSettings> createState() => _SyncSettingsState();
}

class _SyncSettingsState extends State<_SyncSettings> {
  var _working = false;
  String? _error;

  AndroidPrivateAiChatPort get _chat => widget.chat;
  bool get _editable =>
      widget.isCurrent() && _chat.initialized && !_chat.busy && !_working;
  bool get _canSync => _editable && _chat.online && _chat.syncEnabled;

  Future<void> _run(Future<void> Function() action) async {
    if (!_editable) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted && widget.isCurrent()) _error = '同步操作未完成，请重试。';
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    title: const Text('会话同步'),
    content: SizedBox(
      width: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('默认关闭。开启后，只同步这段私聊的往返记录到宿主，不上传 API 密钥或模型设置。'),
          const SizedBox(height: 8),
          const Text(
            '打开此聊天页时，手动同步、成功发送后或宿主恢复连接时会上传和拉取。同一账号下同一个 AI 的已同步记录可在另一台 Android 恢复。',
          ),
          const SizedBox(height: 8),
          const Text(_retentionDisclosure),
          const SizedBox(height: 8),
          SwitchListTile(
            key: const Key('private-ai-sync-switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('同步私聊记录'),
            value: _chat.syncEnabled,
            onChanged: _editable
                ? (enabled) => _run(() => _chat.setSyncEnabled(enabled))
                : null,
          ),
          Text(_syncSummary(_chat, _chat.exchanges)),
          if (!_chat.online) const Text('宿主离线，暂时无法同步。'),
          if (_chat.notice case final String notice) ...[
            const SizedBox(height: 8),
            _Notice(notice),
          ] else if (_error case final String error) ...[
            const SizedBox(height: 8),
            _Notice(error, isError: true),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
      FilledButton(
        key: const Key('private-ai-sync-now'),
        onPressed: _canSync
            ? () {
                if (_canSync) _run(_chat.sync);
              }
            : null,
        child: const Text('立即同步'),
      ),
    ],
  );
}

/// 上下文轮数设置：0=不限制（仍受协议硬上限约束），正整数=只发送最近 N 轮。
/// 只保存在本机该 AI 的加密记录中；不联网校验，不改变模型、密钥或同步授权。
class _ContextTurnsSettings extends StatefulWidget {
  const _ContextTurnsSettings({required this.chat, required this.isCurrent});

  final AndroidPrivateAiChatPort chat;
  final bool Function() isCurrent;

  @override
  State<_ContextTurnsSettings> createState() => _ContextTurnsSettingsState();
}

class _ContextTurnsSettingsState extends State<_ContextTurnsSettings> {
  late final _field = TextEditingController(
    text: '${widget.chat.contextTurns}',
  );
  var _saving = false;
  String? _error;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !widget.isCurrent() || widget.chat.busy) return;
    final raw = _field.text.trim();
    final turns = int.tryParse(raw);
    if (!RegExp(r'^\d{1,6}$').hasMatch(raw) || turns == null) {
      setState(() => _error = '请输入 0（不限制）或不超过 999999 的正整数。');
      return;
    }
    setState(() {
      _error = null;
      _saving = true;
    });
    var saved = false;
    try {
      saved = await widget.chat.setContextTurns(turns);
    } catch (_) {
      // 端口自行给出脱敏提示；不把异常正文带入此界面。
    }
    if (!mounted || !widget.isCurrent()) return;
    if (saved && ModalRoute.of(context)?.isCurrent != false) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _saving = false;
      _error = widget.chat.notice ?? '未保存上下文轮数设置，请重试。';
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    title: const Text('上下文轮数'),
    content: SizedBox(
      width: 440,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('设置发送给模型的历史轮数：0 表示不限制，正整数 N 表示只发送最近 N 轮。'),
          const SizedBox(height: 8),
          Text('当前：${_contextTurnsSummary(widget.chat)}。'),
          const SizedBox(height: 8),
          const Text(
            '协议硬上限 64 轮，本机最多保留 48 轮。选择不限制或超过 64 轮时，实际发送不超过最近 64 轮，并优先保留最新对话；超出协议内容预算时同样从最新一轮收敛，并在对话页如实提示。',
          ),
          const SizedBox(height: 8),
          const Text('设置只保存在本机该 AI 的加密记录中，不联网，不改变模型、密钥或同步授权。'),
          const SizedBox(height: 16),
          TextField(
            key: const Key('private-ai-context-turns-field'),
            controller: _field,
            enabled: widget.isCurrent() && !widget.chat.busy && !_saving,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: '上下文轮数（0=不限制）',
              hintText: '0 或正整数',
              errorText: _error,
              errorMaxLines: 3,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('private-ai-context-turns-save'),
        onPressed: widget.isCurrent() && !widget.chat.busy && !_saving
            ? _save
            : null,
        child: Text(_saving ? '正在保存…' : '保存'),
      ),
    ],
  );
}
