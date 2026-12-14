// The constructor keeps its public named parameters separate from private
// state fields so callers cannot attach a different mutable store later.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../features/model_center/android_local_model_controller.dart';
import '../data/offline_pending_queue.dart';
import '../data/offline_pending_sync.dart';
import '../features/chat/offline_queue_section.dart';
import '../net/android_private_model_api.dart';
import 'android_private_ai_chat_port.dart';

typedef PrivateAiProfile = ({
  String profileId,
  String personaName,
  String personaText,
  int personaVersion,
  String? model,
  String? endpoint,
});
typedef PrivateAiSyncExchange = ({
  int seq,
  String exchangeId,
  String user,
  String assistant,
});
typedef _Exchange = ({String id, String user, String assistant, int? seq});
typedef PrivateAiAgentGenerate = Future<String> Function(
  String endpoint,
  String model,
  String key,
  String persona,
  String text,
  List<({String user, String assistant})> history,
  List<AgentToolSpec> tools,
  AgentToolInvoker callTool,
);
typedef PrivateAiAgentGenerateStream = Stream<String> Function(
  String endpoint,
  String model,
  String key,
  String persona,
  String text,
  List<({String user, String assistant})> history,
  List<AgentToolSpec> tools,
  AgentToolInvoker callTool,
);

/// One Android route, one previously verified owner/device/AI vault scope.
/// This controller never uses the ordinary chat outbox or the host model.
final class AndroidPrivateAiChatController extends AndroidPrivateAiChatPort {
  AndroidPrivateAiChatController({
    required this.aiName,
    required Listenable session,
    required bool Function() isSessionCurrent,
    required bool Function() isHostOnline,
    required Future<Map<String, Object?>?> Function() read,
    required Future<void> Function(Map<String, Object?>) write,
    required Future<PrivateAiProfile> Function() loadProfile,
    Future<String?> Function(String)? loadBehavior,
    required Uri Function(String) parseEndpoint,
    required Future<String> Function(
      String endpoint,
      String model,
      String key,
      String persona,
      String text,
      List<({String user, String assistant})> history,
    )
    generate,
    Stream<String> Function(
      String endpoint,
      String model,
      String key,
      String persona,
      String text,
      List<({String user, String assistant})> history,
    )?
    generateStream,
    bool Function()? agentEnabled,
    List<AgentToolSpec> Function()? agentTools,
    PrivateAiAgentGenerate? generateAgent,
    PrivateAiAgentGenerateStream? generateAgentStream,
    AgentToolInvoker? callAgentTool,
    required VoidCallback closeModel,
    required Future<({List<PrivateAiSyncExchange> items, bool hasMore})>
    Function(String profile, int after)
    list,
    required Future<int> Function(
      String profile,
      String id,
      String user,
      String assistant,
    )
    push,
    DeviceLocalChatBackend? deviceLocal,
    String? Function(PrivateAiChatMode mode)? modePrompt,
    OfflinePendingQueue? offlineQueue,
  }) : _deviceLocal = deviceLocal ?? defaultDeviceLocalBackend(),
       _session = session,
       _current = isSessionCurrent,
       _hostOnline = isHostOnline,
       _read = read,
       _write = write,
       _loadProfile = loadProfile,
       _loadBehavior = loadBehavior,
       _parseEndpoint = parseEndpoint,
       _generate = generate,
       _generateStream = generateStream,
       _agentEnabled = agentEnabled,
       _agentTools = agentTools,
       _generateAgent = generateAgent,
       _generateAgentStream = generateAgentStream,
       _callAgentTool = callAgentTool,
       _closeModel = closeModel,
       _list = list,
       _push = push,
       _offlineQueue = offlineQueue,
       _modePrompt = modePrompt {
    _wasOnline = _hostOnline();
    session.addListener(_sessionChanged);
  }

  final Listenable _session;
  final bool Function() _current, _hostOnline;
  final Future<Map<String, Object?>?> Function() _read;
  final Future<void> Function(Map<String, Object?>) _write;
  final Future<PrivateAiProfile> Function() _loadProfile;
  final Future<String?> Function(String)? _loadBehavior;
  final Uri Function(String) _parseEndpoint;
  final Future<String> Function(
    String,
    String,
    String,
    String,
    String,
    List<({String user, String assistant})>,
  )
  _generate;
  final Stream<String> Function(
    String,
    String,
    String,
    String,
    String,
    List<({String user, String assistant})>,
  )?
  _generateStream;
  final bool Function()? _agentEnabled;
  final List<AgentToolSpec> Function()? _agentTools;
  final PrivateAiAgentGenerate? _generateAgent;
  final PrivateAiAgentGenerateStream? _generateAgentStream;
  final AgentToolInvoker? _callAgentTool;
  final VoidCallback _closeModel;
  final Future<({List<PrivateAiSyncExchange> items, bool hasMore})> Function(
    String,
    int,
  )
  _list;
  final Future<int> Function(String, String, String, String) _push;
  final DeviceLocalChatBackend _deviceLocal;

  /// Optional encrypted local queue for messages the host could not take.
  /// Null keeps the existing behaviour: nothing is queued anywhere.
  final OfflinePendingQueue? _offlineQueue;

  /// One replay at a time: reconnect, manual retry and a failed send must not
  /// produce overlapping replays.
  Future<OfflineSyncReport>? _offlineSyncInFlight;

  /// 会话模式提示解析器（由装配侧接入插件状态）。为空表示未接入任何模式
  /// 插件，工作/开发模式不可选。
  final String? Function(PrivateAiChatMode mode)? _modePrompt;

  static const _limit = 48;
  static const _userBytes = 4096;
  static const _assistantBytes = 8192;

  /// 模型协议硬上限，与 `AndroidPrivateModelApi` 的请求校验保持一致（该传输
  /// 文件不在本票改动范围）。本机保留上限是 [_limit]（48 轮）；发送窗口在此
  /// 基础上再按协议的内容单位/请求体预算收敛，始终优先保留最新轮次。
  static const maxProtocolTurns = 64;
  static const _protocolMaxContentUnits = 256 * 1024;
  static const _protocolMaxBodyBytes = 1024 * 1024;

  /// 请求体字节估算预留余量，吸收与传输层 JSON 结构的细微差异，避免越界。
  static const _bodyByteMargin = 64 * 1024;

  /// 用户可保存的上下文轮数上限（0=不限制）。超过协议硬上限的设定仍按协议
  /// 收敛并如实提示，不在此处拒绝。
  static const _maxContextTurnsSetting = 999999;

  static final _random = Random.secure();
  bool _busy = false, _initialized = false, _invalid = false, _disposed = false;
  late bool _wasOnline;
  String? _notice;
  String? _lastContextNotice;
  String? _pendingUser;
  String _pendingAssistant = '';
  var _saved = const _PrivateAiRecord();

  /// 会话级模式，只在内存中保存，不写入 [_saved] 或任何持久化快照。
  PrivateAiChatMode _mode = PrivateAiChatMode.chat;

  @override
  final String aiName;
  @override
  bool get isCurrent => !_disposed && !_invalid && _current();
  @override
  bool get busy => _busy;
  @override
  bool get initialized => _initialized && isCurrent;
  @override
  bool get online => isCurrent && _hostOnline();
  @override
  bool get localConfigured => isCurrent && _deviceLocal.isSelected;
  @override
  String? get model =>
      isCurrent ? (_deviceLocal.isSelected ? '手机本机模型' : _saved.model) : null;
  @override
  String? get endpoint => isCurrent ? _saved.endpoint : null;
  @override
  String? get personaName => isCurrent ? _saved.personaName : null;
  @override
  String? get personaText => isCurrent ? _saved.personaText : null;
  @override
  int? get personaVersion => isCurrent ? _saved.personaVersion : null;
  @override
  String? get behaviorSnapshot => isCurrent ? _saved.behaviorSnapshot : null;
  @override
  String? get notice => isCurrent ? _notice : null;
  @override
  bool get keyConfigured => isCurrent && _saved.key != null;
  @override
  bool get syncEnabled => isCurrent && _saved.syncEnabled;
  @override
  bool get streamEnabled => isCurrent && _saved.streamEnabled;

  /// 用户自选的上下文轮数（本机持久化）：0=不限制，正整数=最近 N 轮。
  @override
  int get contextTurns => isCurrent ? _saved.contextTurns : 0;

  /// 最近一次发送因协议上限收敛上下文的如实说明；null 表示未发生收敛。
  @override
  String? get lastContextNotice => isCurrent ? _lastContextNotice : null;

  @override
  PrivateAiChatMode get mode {
    if (!isCurrent || _mode == PrivateAiChatMode.chat) {
      return PrivateAiChatMode.chat;
    }
    // 动态投影：附加提示已不可用（插件停用、卸载或配置失效）时读取即是对话
    // 模式；原始选择保留到 send 判定或 setMode 修正，getter 不改写状态。
    return _promptFor(_mode) == null ? PrivateAiChatMode.chat : _mode;
  }

  @override
  bool setMode(PrivateAiChatMode mode) {
    if (!isCurrent) return false;
    if (mode == PrivateAiChatMode.chat) {
      _mode = PrivateAiChatMode.chat;
      _notice = null;
      notifyListeners();
      return true;
    }
    if (_promptFor(mode) == null) {
      _notice = mode == PrivateAiChatMode.work
          ? '工作模式暂不可用：请先安装并启用工作模式插件，并配置工作提示。'
          : '开发模式暂不可用：请先安装并启用工作模式插件，并配置开发提示。';
      notifyListeners();
      return false;
    }
    _mode = mode;
    _notice = null;
    notifyListeners();
    return true;
  }

  /// 当前模式可用的附加提示；对话模式返回空字符串，模式不可用返回 null。
  String? _promptFor(PrivateAiChatMode mode) {
    if (mode == PrivateAiChatMode.chat) return '';
    final prompt = _modePrompt?.call(mode);
    return prompt == null || prompt.isEmpty ? null : prompt;
  }

  /// The turn being generated right now. It is shown immediately instead of
  /// waiting for the provider, and it is only persisted once the answer passed
  /// validation; a failed or interrupted turn keeps it out of the record.
  @override
  String? get pendingUserText => isCurrent ? _pendingUser : null;
  @override
  String get pendingAssistantText => isCurrent ? _pendingAssistant : '';
  @override
  List<PrivateAiExchange> get exchanges => isCurrent
      ? List.unmodifiable([
          for (final item in _saved.exchanges)
            (user: item.user, assistant: item.assistant, seq: item.seq),
        ])
      : const [];

  @override
  int get hostPendingCount => isCurrent
      ? _saved.exchanges
            .where(
              (item) =>
                  item.seq == null && !_saved.localOnlyIds.contains(item.id),
            )
            .length
      : 0;

  @override
  bool localOnlyAt(int index) {
    if (!isCurrent || index < 0 || index >= _saved.exchanges.length) {
      return false;
    }
    return _saved.localOnlyIds.contains(_saved.exchanges[index].id);
  }

  void _sessionChanged() {
    if (_disposed || _invalid) return;
    if (!_current()) {
      _invalid = true;
      _saved = const _PrivateAiRecord();
      _pendingUser = null;
      _pendingAssistant = '';
      _lastContextNotice = null;
      _mode = PrivateAiChatMode.chat;
      _closeModel();
      notifyListeners();
      return;
    }
    final reconnect = !_wasOnline && online;
    _wasOnline = online;
    notifyListeners();
    if (reconnect) _autoSync();
  }

  void _autoSync() {
    if (initialized &&
        online &&
        syncEnabled &&
        _saved.profileId != null &&
        !_busy) {
      unawaited(sync());
    }
    if (offlineQueueAvailable) unawaited(retryOffline());
  }

  /// True only when an encrypted local vault exists on this platform.
  bool get offlineQueueAvailable => _offlineQueue?.available ?? false;

  Future<int> offlinePendingCount() async =>
      (await _offlineQueue?.pending())?.length ?? 0;

  Future<DateTime?> offlineLastSyncAt() async => _offlineQueue?.lastSyncAt();

  Future<void> clearOfflineQueue() async => _offlineQueue?.clear();

  /// Page-facing binding for the collapsible offline section, or null when no
  /// encrypted vault is wired. The chat port itself stays unchanged.
  OfflineQueueBinding? get offlineQueueBinding =>
      _offlineQueue == null ? null : _ControllerOfflineBinding(this);

  /// Replays the local queue through the very same host push the ordinary sync
  /// uses, so idempotency, authorization and visibility stay on the host.
  ///
  /// Single-flight: a reconnect replay, a manual retry and a failed-send
  /// enqueue may overlap, but only one replay runs at a time and every queue
  /// mutation is serialised by the queue itself.
  Future<OfflineSyncReport> retryOffline() {
    final queue = _offlineQueue;
    if (queue == null || !queue.available) {
      return Future<OfflineSyncReport>.value(
        const OfflineSyncReport(pushed: 0, dropped: 0, kept: 0),
      );
    }
    final existing = _offlineSyncInFlight;
    if (existing != null) return existing;
    final run = OfflinePendingSync(
      push:
          (
            String profile, {
            required String exchangeId,
            required String user,
            required String assistant,
          }) => _push(profile, exchangeId, user, assistant),
      queue: queue,
    ).run();
    _offlineSyncInFlight = run;
    return run.whenComplete(() {
      if (identical(_offlineSyncInFlight, run)) _offlineSyncInFlight = null;
    });
  }

  Future<int> _pushOrQueue(
    String profile,
    String id,
    String user,
    String assistant,
  ) => pushOrQueueAfterFailure(
    () => _push(profile, id, user, assistant),
    () => _enqueueOffline(profile, id, user, assistant),
  );

  Future<void> _enqueueOffline(
    String profile,
    String id,
    String user,
    String assistant,
  ) async {    final queue = _offlineQueue;
    if (queue == null || !queue.available) return;
    await queue.enqueue(
      OfflinePendingItem(
        profile: profile,
        exchangeId: id,
        user: user,
        assistant: assistant,
        attempt: 0,
        createdAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
  }

  Future<bool> _action(
    Future<bool> Function() action, {
    required String failure,
    bool requireInitialized = true,
  }) async {
    if (!isCurrent || _busy || (requireInitialized && !_initialized)) {
      return false;
    }
    _busy = true;
    _notice = null;
    notifyListeners();
    try {
      if (!isCurrent) return false;
      return await action();
    } catch (_) {
      if (isCurrent) _notice = failure;
      return false;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> initialize() async {
    await _action(
      () async {
        final json = await _read();
        if (!isCurrent) return false;
        if (json != null) {
          _saved = _PrivateAiRecord.decode(json, _parseEndpoint);
        }
        await _deviceLocal.ensureReady();
        if (!isCurrent) return false;
        _initialized = true;
        return true;
      },
      failure: '无法读取这台手机保存的私聊数据。请返回后重试。',
      requireInitialized: false,
    );
    _autoSync();
  }

  Future<bool> _save(_PrivateAiRecord next) async {
    if (!isCurrent) return false;
    final record = next.toJson();
    if (utf8.encode(jsonEncode(record)).length > 1024 * 1024) {
      return _reject('本机私聊数据达到空间上限，这次未保存；已有记录不会丢失。');
    }
    await _write(record);
    if (!isCurrent) return false;
    _saved = next;
    return true;
  }

  bool _reject(String notice) {
    if (isCurrent) _notice = notice;
    return false;
  }

  @override
  Future<bool> loadHostProfile() => _action(() async {
    if (!online) return _reject('请先连接宿主，再读取 AI 档案。');
    final profile = await _loadProfile();
    if (!isCurrent || !online) return false;
    validateId(profile.profileId);
    if (!_text(profile.personaName, 512) ||
        !_text(profile.personaText, 48 * 1024) ||
        profile.personaVersion < 1) {
      return _reject('宿主没有返回可用的人格。请先在 AI 配置中填写人格。');
    }
    if (_saved.profileId != null && _saved.profileId != profile.profileId) {
      return _reject('AI 档案已变更，旧私聊不会自动转移到新档案。');
    }
    final behavior = await _loadBehavior?.call(profile.profileId);
    if (!isCurrent || !online) return false;
    return _save(
      _PrivateAiRecord(
        profileId: profile.profileId,
        personaName: profile.personaName,
        personaText: profile.personaText,
        personaVersion: profile.personaVersion,
        behaviorSnapshot: behavior != null && _text(behavior, 4096)
            ? behavior
            : _saved.behaviorSnapshot,
        model: _saved.model ?? profile.model,
        endpoint: _saved.endpoint ?? profile.endpoint,
        key: _saved.key,
        after: _saved.after,
        exchanges: _saved.exchanges,
        syncEnabled: _saved.syncEnabled,
        streamEnabled: _saved.streamEnabled,
        localOnlyIds: _saved.localOnlyIds,
      ),
    );
  }, failure: '无法读取本人 AI 的人格。请检查宿主、账号归属和人格是否已配置。');

  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) => _action(() async {
    final String url;
    try {
      url = _parseEndpoint(endpoint.trim()).toString();
    } on FormatException {
      return _reject('请输入以 /chat/completions 结尾的 HTTPS API 地址。');
    }
    final selectedModel = model.trim();
    if (!_text(selectedModel, 256) || _control.hasMatch(selectedModel)) {
      return _reject('请输入有效的模型名称。');
    }
    final key = apiKey == null || apiKey.isEmpty
        ? (url == _saved.endpoint ? _saved.key : null)
        : apiKey;
    if (key == null ||
        key.isEmpty ||
        key.length > 4096 ||
        key.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e)) {
      return _reject('请为此 API 地址填写有效密钥。更换地址需要重新输入。');
    }
    if (url.contains(key) || selectedModel.contains(key)) {
      return _reject('请不要把密钥写入 API 地址或模型名称。');
    }
    return _save(_saved.withModel(selectedModel, url, key));
  }, failure: '无法在手机上保存模型设置。');

  @override
  Future<bool> send(String text) async {
    final sent = await _action(() async {
      await _deviceLocal.ensureReady();
      if (!isCurrent) return false;
      final record = _saved;
      final url = record.endpoint;
      final model = record.model;
      final key = record.key;
      final persona = record.personaText;
      if (persona == null) {
        return _reject('请先读取人格并设置手机的模型和 API 密钥。');
      }
      // 模式快照：先读取原始选择再判定。发送时附加提示已失效则恢复对话模式
      // 并拒绝本次发送；绝不静默按对话模式发出，也绝不拼接过期提示。
      final selectedMode = _mode;
      var personaSnapshot = persona;
      if (selectedMode != PrivateAiChatMode.chat) {
        final prompt = _promptFor(selectedMode);
        if (prompt == null) {
          _mode = PrivateAiChatMode.chat;
          return _reject(
            selectedMode == PrivateAiChatMode.work
                ? '工作模式提示已失效（插件停用、卸载或配置被清空），已恢复对话模式；本次未发送，请确认后再发。'
                : '开发模式提示已失效（插件停用、卸载或配置被清空），已恢复对话模式；本次未发送，请确认后再发。',
          );
        }
        personaSnapshot = '$persona\n$prompt';
      }
      if (!_text(text, _userBytes) || (key != null && text.contains(key))) {
        return _reject('消息为空、过长或包含密钥，未发送。');
      }
      final hostPending = record.exchanges.where(
        (item) => item.seq == null && !record.localOnlyIds.contains(item.id),
      );
      if (hostPending.length == _limit) {
        return _reject('本机待同步记录已满。连接宿主并同步后可继续私聊。');
      }
      // 上下文窗口：按用户设定（0=不限制）取本机可用历史，再按协议硬上限
      // 与内容预算从最新一轮往回收敛；发生收敛时如实记录，绝不静默声称“全部”。
      final available = [
        for (final turn in record.exchanges)
          (user: turn.user, assistant: turn.assistant),
      ];
      final window = contextWindowFor(
        available: available,
        requested: record.contextTurns,
        persona: personaSnapshot,
        text: text,
      );
      final history = window.turns;
      _lastContextNotice = window.trimmed
          ? '上下文超出模型协议上限：本次发送最近 ${history.length} 轮'
                '（本机保存 ${available.length} 轮，设定 '
                '${record.contextTurns == 0 ? '不限制' : '${record.contextTurns} 轮'}）。'
          : null;
      // Show the outgoing turn before any model wait: the previous behavior
      // left the screen unchanged until the whole answer had arrived.
      _pendingUser = text;
      _pendingAssistant = '';
      notifyListeners();
      String answer;
      try {
        if (_deviceLocal.isSelected) {
          final local = await _deviceLocal.replyIfLocal(
            persona: personaSnapshot,
            text: text,
            history: history,
          );
          if (local == null) {
            return _reject('本机模型选择已变化，请重新确认；未发送到远程服务。');
          }
          answer = local;
        } else {
          if (url == null || model == null || key == null) {
            return _reject('请先读取人格并设置手机的模型和 API 密钥。');
          }
          final stream = _generateStream;
          final agentGenerate = _generateAgent;
          final agentCall = _callAgentTool;
          final agentTools = (_agentEnabled?.call() ?? false)
              ? _agentTools?.call() ?? const <AgentToolSpec>[]
              : const <AgentToolSpec>[];
          final useAgent =
              agentGenerate != null &&
              agentCall != null &&
              agentTools.isNotEmpty;

          Future<String> collect(Stream<String> deltas) async {
            final streamed = StringBuffer();
            var lastPaint = DateTime.fromMillisecondsSinceEpoch(0);
            await for (final delta in deltas) {
              if (!isCurrent) return '';
              streamed.write(delta);
              _pendingAssistant = streamed.toString();
              // Repaint on a small cadence, not once per network chunk.
              final now = DateTime.now();
              if (now.difference(lastPaint) >=
                  const Duration(milliseconds: 40)) {
                lastPaint = now;
                notifyListeners();
              }
            }
            return streamed.toString();
          }

          Future<String> plain() async {
            if (record.streamEnabled && stream != null) {
              return collect(
                stream(url, model, key, personaSnapshot, text, history),
              );
            }
            return _generate(url, model, key, personaSnapshot, text, history);
          }

          Future<String> agent() async {
            final agentStream = _generateAgentStream;
            if (record.streamEnabled && agentStream != null) {
              return collect(
                agentStream(
                  url,
                  model,
                  key,
                  personaSnapshot,
                  text,
                  history,
                  agentTools,
                  agentCall!,
                ),
              );
            }
            return agentGenerate!(
              url,
              model,
              key,
              personaSnapshot,
              text,
              history,
              agentTools,
              agentCall!,
            );
          }

          try {
            answer = useAgent ? await agent() : await plain();
          } on Object {
            if (!useAgent || !isCurrent) rethrow;
            // Agent-only failures never strand the user's turn. Clear any
            // ephemeral agent preview before starting the ordinary text path.
            _pendingAssistant = '';
            answer = await plain();
          }
        }
      } finally {
        _pendingUser = null;
        _pendingAssistant = '';
      }
      if (!isCurrent) return false;
      if (!_text(answer, _assistantBytes) ||
          (key != null && answer.contains(key))) {
        return _reject('模型返回了无效内容，未保存；输入仍可重试。');
      }
      final id = List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final saved = await _save(
        record.withHistory(
          [
            ...record.exchanges,
            (id: id, user: text, assistant: answer, seq: null),
          ],
          record.after,
          localOnlyId: record.syncEnabled ? null : id,
        ),
      );
      if (saved &&
          record.localOnlyIds.isNotEmpty &&
          record.exchanges.length == _limit) {
        _notice = '本机保留最近 48 轮对话；较早的本机记录会自动移除。';
      }
      return saved;
    }, failure: '未能完成私聊。请检查模型、密钥及模型服务的网络连接。');
    if (sent) _autoSync();
    return sent;
  }

  @override
  Future<void> setSyncEnabled(bool enabled) async {
    await _action(() async {
      if (enabled && _saved.profileId == null) {
        return _reject('请先读取本人 AI 档案，再开启同步。');
      }
      return _save(_saved.withSync(enabled));
    }, failure: '无法保存同步设置。');
  }

  @override
  Future<void> setStreamEnabled(bool enabled) async {
    // A local display/transport choice, not an authorization: no host round
    // trip is needed, and the choice stays in this AI's encrypted vault scope.
    await _action(
      () async => _save(_saved.withStream(enabled)),
      failure: '无法保存流式回答设置。',
    );
  }

  @override
  Future<bool> setContextTurns(int turns) => _action(() async {
    if (turns < 0 || turns > _maxContextTurnsSetting) {
      return _reject('上下文轮数需为 0（不限制）或不超过 $_maxContextTurnsSetting 的正整数。');
    }
    return _save(_saved.withContextTurns(turns));
  }, failure: '无法保存上下文轮数设置。');

  @override
  Future<void> sync() async {
    if (!isCurrent) return;
    await _action(() async {
      if (!online || !syncEnabled) {
        return _reject('同步已关闭或宿主未连接；本机记录会保留。');
      }
      final profile = _saved.profileId;
      if (profile == null) return _reject('请先读取本人 AI 档案，再同步记录。');
      bool canSync() => isCurrent && online && syncEnabled;
      for (final item in _saved.exchanges.where((item) => item.seq == null)) {
        if (!canSync()) return false;
        final key = _saved.key;
        if (key != null &&
            (item.user.contains(key) || item.assistant.contains(key))) {
          return _reject('有记录包含当前密钥，未同步。');
        }
        final seq = await _pushOrQueue(profile, item.id, item.user, item.assistant);
        if (!canSync()) return false;
        if (seq < 1 ||
            _saved.exchanges.any(
              (old) => old.seq == seq && old.id != item.id,
            )) {
          throw const FormatException();
        }
        if (!await _save(
          _saved.withHistory([
            for (final old in _saved.exchanges)
              if (old.id == item.id)
                (id: old.id, user: old.user, assistant: old.assistant, seq: seq)
              else
                old,
          ], _saved.after),
        )) {
          return false;
        }
      }
      // Do not advance the download cursor to a POST receipt: there may be
      // earlier turns from another Android device between that ACK and the head.
      for (var page = 0; page < 3; page++) {
        if (!canSync()) return false;
        var after = _saved.after;
        final result = await _list(profile, after);
        if (!canSync()) return false;
        final rows = {for (final item in _saved.exchanges) item.id: item};
        for (final item in result.items) {
          if (item.seq != after + 1 ||
              !_text(item.user, _userBytes) ||
              !_text(item.assistant, _assistantBytes)) {
            throw const FormatException();
          }
          after = item.seq;
          final old = rows[item.exchangeId];
          if (old != null &&
              (old.user != item.user ||
                  old.assistant != item.assistant ||
                  (old.seq != null && old.seq != item.seq))) {
            throw const FormatException();
          }
          rows[item.exchangeId] = (
            id: item.exchangeId,
            user: item.user,
            assistant: item.assistant,
            seq: item.seq,
          );
        }
        if (result.items.isNotEmpty &&
            !await _save(_saved.withHistory(rows.values.toList(), after))) {
          return false;
        }
        if (!result.hasMore) {
          _notice = '私聊记录已同步。';
          return true;
        }
      }
      _notice = '已同步部分记录，可继续同步。';
      return true;
    }, failure: '同步未确认。记录仍保存在手机；可重新同步，不会重新生成回复。');
  }

  static final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
  static bool _text(String text, int limit) =>
      text.length <= limit &&
      text.trim().isNotEmpty &&
      !text.runes.any((rune) => rune >= 0xd800 && rune <= 0xdfff) &&
      utf8.encode(text).length <= limit;

  /// 构造发送给模型的上下文窗口：从最新一轮往回取，保持连续且最新优先。
  /// [available] 按时间升序（最旧在前）；[requested] 为 0 表示不限制（取全部
  /// 可用），正整数表示最近 N 轮。窗口先受 [maxProtocolTurns] 约束，再受协议
  /// 内容单位与请求体字节预算约束。返回的 `trimmed` 为真表示协议预算迫使窗口
  /// 小于用户期望（或可用量），调用方必须如实提示，不能静默声称发送了全部。
  @visibleForTesting
  static ({List<({String user, String assistant})> turns, bool trimmed})
  contextWindowFor({
    required List<({String user, String assistant})> available,
    required int requested,
    required String persona,
    required String text,
  }) {
    final wanted = requested == 0
        ? available.length
        : min(requested, available.length);
    final count = min(wanted, maxProtocolTurns);
    final newestFirst = available.reversed.take(count).toList();
    final kept = <({String user, String assistant})>[];
    var units = persona.length + text.length;
    for (final turn in newestFirst) {
      final next = units + turn.user.length + turn.assistant.length;
      if (next > _protocolMaxContentUnits) break;
      kept.add(turn);
      units = next;
    }
    var history = kept.reversed.toList();
    while (history.isNotEmpty &&
        _encodedBodyBytes(persona, text, history) >
            _protocolMaxBodyBytes - _bodyByteMargin) {
      history = history.sublist(1);
    }
    return (turns: history, trimmed: history.length < wanted);
  }

  /// 与传输层一致的请求体消息结构字节估算（仅用于窗口收敛，含安全余量）。
  static int _encodedBodyBytes(
    String persona,
    String text,
    List<({String user, String assistant})> history,
  ) => utf8
      .encode(
        jsonEncode({
          'messages': [
            if (persona.trim().isNotEmpty)
              {'role': 'system', 'content': persona},
            for (final turn in history) ...[
              {'role': 'user', 'content': turn.user},
              {'role': 'assistant', 'content': turn.assistant},
            ],
            {'role': 'user', 'content': text},
          ],
        }),
      )
      .length;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _session.removeListener(_sessionChanged);
    _saved = const _PrivateAiRecord();
    _pendingUser = null;
    _pendingAssistant = '';
    _lastContextNotice = null;
    _mode = PrivateAiChatMode.chat;
    _closeModel();
    super.dispose();
  }
}

class _PrivateAiRecord {
  const _PrivateAiRecord({
    this.profileId,
    this.personaName,
    this.personaText,
    this.personaVersion,
    this.behaviorSnapshot,
    this.model,
    this.endpoint,
    this.key,
    this.syncEnabled = false,
    this.streamEnabled = false,
    this.after = 0,
    this.exchanges = const [],
    this.localOnlyIds = const <String>{},
    this.contextTurns = 0,
  });

  final String? profileId,
      personaName,
      personaText,
      behaviorSnapshot,
      model,
      endpoint,
      key;
  final int? personaVersion;
  final bool syncEnabled;
  final bool streamEnabled;
  final int after;
  final List<_Exchange> exchanges;

  /// 用户自选的上下文轮数（0=不限制）。随本机加密记录持久化；旧快照缺省为 0。
  final int contextTurns;

  /// Ids created explicitly for local-only retention. Missing ids in legacy
  /// snapshots are host-pending, never local-only, so upgrades stay lossless.
  final Set<String> localOnlyIds;

  _PrivateAiRecord withModel(String model, String endpoint, String key) =>
      _PrivateAiRecord(
        profileId: profileId,
        personaName: personaName,
        personaText: personaText,
        personaVersion: personaVersion,
        behaviorSnapshot: behaviorSnapshot,
        model: model,
        endpoint: endpoint,
        key: key,
        after: after,
        exchanges: exchanges,
        syncEnabled: syncEnabled,
        streamEnabled: streamEnabled,
        localOnlyIds: localOnlyIds,
        contextTurns: contextTurns,
      );

  _PrivateAiRecord withContextTurns(int turns) => _PrivateAiRecord(
    profileId: profileId,
    personaName: personaName,
    personaText: personaText,
    personaVersion: personaVersion,
    behaviorSnapshot: behaviorSnapshot,
    model: model,
    endpoint: endpoint,
    key: key,
    after: after,
    exchanges: exchanges,
    syncEnabled: syncEnabled,
    streamEnabled: streamEnabled,
    localOnlyIds: localOnlyIds,
    contextTurns: turns,
  );

  _PrivateAiRecord withSync(bool enabled) => _PrivateAiRecord(
    profileId: profileId,
    personaName: personaName,
    personaText: personaText,
    personaVersion: personaVersion,
    behaviorSnapshot: behaviorSnapshot,
    model: model,
    endpoint: endpoint,
    key: key,
    after: after,
    exchanges: exchanges,
    syncEnabled: enabled,
    // Enabling sync is the explicit opt-in for previously local-only rows.
    // Disabling it never reclassifies or drops rows already awaiting the host.
    localOnlyIds: enabled ? const <String>{} : localOnlyIds,
    contextTurns: contextTurns,
  );

  _PrivateAiRecord withStream(bool enabled) => _PrivateAiRecord(
    profileId: profileId,
    personaName: personaName,
    personaText: personaText,
    personaVersion: personaVersion,
    behaviorSnapshot: behaviorSnapshot,
    model: model,
    endpoint: endpoint,
    key: key,
    after: after,
    exchanges: exchanges,
    syncEnabled: syncEnabled,
    streamEnabled: enabled,
    localOnlyIds: localOnlyIds,
    contextTurns: contextTurns,
  );

  _PrivateAiRecord withHistory(
    List<_Exchange> rows,
    int after, {
    String? localOnlyId,
  }) {
    final synced = rows.where((item) => item.seq != null).toList()
      ..sort((a, b) => a.seq!.compareTo(b.seq!));
    final rowIds = rows.map((item) => item.id).toSet();
    final localIds = <String>{
      for (final id in localOnlyIds)
        if (rowIds.contains(id)) id,
      ?localOnlyId,
    };
    final unsynced = rows.where((item) => item.seq == null).toList();
    final hostPending = unsynced.where((item) => !localIds.contains(item.id));
    final retainedLocal = unsynced
        .where((item) => localIds.contains(item.id))
        .toList();
    final localCapacity =
        AndroidPrivateAiChatController._limit - hostPending.length;
    final keptLocalIds = retainedLocal.reversed
        .take(localCapacity)
        .map((item) => item.id)
        .toSet();
    final retainedUnsynced = unsynced.where(
      (item) => !localIds.contains(item.id) || keptLocalIds.contains(item.id),
    );
    return _PrivateAiRecord(
      profileId: profileId,
      personaName: personaName,
      personaText: personaText,
      personaVersion: personaVersion,
      behaviorSnapshot: behaviorSnapshot,
      model: model,
      endpoint: endpoint,
      key: key,
      after: after,
      exchanges: [
        ...synced.reversed
            .take(
              AndroidPrivateAiChatController._limit -
                  hostPending.length -
                  keptLocalIds.length,
            )
            .toList()
            .reversed,
        ...retainedUnsynced,
      ],
      syncEnabled: syncEnabled,
      streamEnabled: streamEnabled,
      localOnlyIds: keptLocalIds,
      contextTurns: contextTurns,
    );
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'profileId': profileId,
    'personaName': personaName,
    'personaText': personaText,
    'personaVersion': personaVersion,
    'behaviorSnapshot': behaviorSnapshot,
    'model': model,
    'endpoint': endpoint,
    'key': key,
    'after': after,
    'syncEnabled': syncEnabled,
    'streamEnabled': streamEnabled,
    'localOnlyIds': localOnlyIds.toList()..sort(),
    'contextTurns': contextTurns,
    'exchanges': [
      for (final item in exchanges)
        {
          'id': item.id,
          'user': item.user,
          'assistant': item.assistant,
          'seq': item.seq,
        },
    ],
  };

  static _PrivateAiRecord decode(
    Map<String, Object?> data,
    Uri Function(String) parseEndpoint,
  ) {
    final profile = data['profileId'] as String?;
    if (profile != null) validateId(profile);
    final endpoint = data['endpoint'] as String?;
    if (endpoint != null && parseEndpoint(endpoint).toString() != endpoint) {
      throw const FormatException();
    }
    final after = data['after'];
    final raw = data['exchanges'];
    if (data['version'] != 1 ||
        after is! int ||
        after < 0 ||
        data['syncEnabled'] is! bool ||
        raw is! List ||
        raw.length > AndroidPrivateAiChatController._limit) {
      throw const FormatException();
    }
    final streamEnabled = data['streamEnabled'];
    // Older snapshots have no streaming choice; a non-boolean value is corrupt
    // rather than a silent preference change.
    if (streamEnabled != null && streamEnabled is! bool) {
      throw const FormatException();
    }
    final ids = <String>{};
    final seqs = <int>{};
    final rows = <_Exchange>[];
    for (final value in raw) {
      if (value is! Map) throw const FormatException();
      final id = value['id'] as String;
      final user = value['user'] as String;
      final assistant = value['assistant'] as String;
      final seq = value['seq'] as int?;
      validateId(id);
      if (!ids.add(id) || (seq != null && (seq < 1 || !seqs.add(seq)))) {
        throw const FormatException();
      }
      rows.add((id: id, user: user, assistant: assistant, seq: seq));
    }
    final rawLocalIds = data['localOnlyIds'] ?? const <Object?>[];
    if (rawLocalIds is! List) throw const FormatException();
    final localIds = <String>{};
    for (final value in rawLocalIds) {
      if (value is! String ||
          !localIds.add(value) ||
          !rows.any((row) => row.id == value && row.seq == null)) {
        throw const FormatException();
      }
    }
    // 旧快照没有该字段：缺省为 0（不限制）。有字段则必须是非负整数。
    final contextTurns = data['contextTurns'];
    if (contextTurns is! int? ||
        (contextTurns != null &&
            (contextTurns < 0 ||
                contextTurns >
                    AndroidPrivateAiChatController._maxContextTurnsSetting))) {
      throw const FormatException();
    }
    return _PrivateAiRecord(
      profileId: profile,
      personaName: data['personaName'] as String?,
      personaText: data['personaText'] as String?,
      personaVersion: data['personaVersion'] as int?,
      behaviorSnapshot: data['behaviorSnapshot'] as String?,
      model: data['model'] as String?,
      endpoint: endpoint,
      key: data['key'] as String?,
      after: after,
      syncEnabled: data['syncEnabled'] as bool,
      streamEnabled: streamEnabled as bool? ?? false,
      exchanges: rows,
      localOnlyIds: localIds,
      contextTurns: contextTurns ?? 0,
    );
  }
}

/// Adapter that exposes the controller's queue to the page section without
/// widening the chat port.
final class _ControllerOfflineBinding implements OfflineQueueBinding {
  _ControllerOfflineBinding(this._controller);

  final AndroidPrivateAiChatController _controller;

  @override
  bool get available => _controller.offlineQueueAvailable;

  @override
  Future<int> pendingCount() => _controller.offlinePendingCount();

  @override
  Future<DateTime?> lastSyncAt() => _controller.offlineLastSyncAt();

  @override
  Future<void> retry() => _controller.retryOffline();

  @override
  Future<void> clear() => _controller.clearOfflineQueue();
}

/// Runs [push]; when it fails, tries to keep the item locally and then
/// rethrows the **original** failure with its own stack.
///
/// A queue write problem (Keystore, disk, record IO) must never replace the
/// push failure, so it is swallowed: the caller's failure prompt and the
/// ordinary sync semantics stay exactly as they were.
Future<int> pushOrQueueAfterFailure(
  Future<int> Function() push,
  Future<void> Function() enqueue,
) async {
  try {
    return await push();
  } catch (error, stackTrace) {
    try {
      await enqueue();
    } catch (_) {
      // Deliberately swallowed: the local cache is best effort here.
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
}
