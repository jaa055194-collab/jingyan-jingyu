/// 群语音房页面（阶段七，FR-34、AC-21）。
///
/// 该页面只做“房间里的 UI 与用户动作”，不接触原生通道、不播放声音：
/// * 采集：按住 [_pressKey] 时调用注入的 `recordUtterance`，松手后把字节交给
///   已注入的 [VoiceRoomStream.speak]；未注入时诚实禁用；
/// * 播放：收到房内转发语音或 AI 语音后只入列“待播放”，必须由用户点播放
///   才会调用注入的 `playAudio`（测试会断言绝不自动播放）；
/// * 文字伴聊：仅本地展示，并明确说明“由消息页承载”，本页不写消息历史；
/// * 点名 AI：提示词 → `room.ai.prompt`，转写直接展示，音频同样待播放；
/// * 未接 stream / 回调时按钮禁用并显示原因，不假装可用。
///
/// 生命周期：页面订阅注入的 [VoiceRoomStream] 事件，并在 dispose 时关闭它
/// （Lead 接线时应按页面生命周期创建该 stream）。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/voice_room_api.dart';
import '../../net/voice_room_stream.dart';
import '../../ui/ui.dart';

/// 一条待播放的房内音频。
class _QueuedAudio {
  _QueuedAudio({
    required this.label,
    required this.mime,
    required this.bytes,
  });

  final String label;
  final String mime;
  final Uint8List bytes;
}

/// 群语音房页面。
class VoiceRoomScreen extends StatefulWidget {
  const VoiceRoomScreen({
    super.key,
    required this.conversationId,
    this.loadStatus,
    this.stream,
    this.recordUtterance,
    this.playAudio,
    this.updateListenEnabled,
  });

  /// 群会话 id。
  final String conversationId;

  /// 状态读取（生产为 `VoiceRoomApi.readStatus(conversationId)`）。
  final Future<VoiceRoomStatus> Function()? loadStatus;

  /// 已连接的实时会话（生产由 `VoiceRoomStream` 构造并 connect）。
  final VoiceRoomStream? stream;

  /// 采集一句语音（生产接 stage-seven 原生封装；测试注入 fake）。
  final Future<Uint8List?> Function()? recordUtterance;

  /// 播放一段音频（生产接既有播放通道；测试注入 fake 并断言不自动调用）。
  final Future<void> Function(List<int> bytes, String mime)? playAudio;

  /// 群主切换 AI 旁听开关（可选；不注入则不显示开关）。
  final Future<bool> Function(bool enabled)? updateListenEnabled;

  @override
  State<VoiceRoomScreen> createState() => _VoiceRoomScreenState();
}

class _VoiceRoomScreenState extends State<VoiceRoomScreen> {
  static const Key _statusKey = Key('voice-room-status');
  static const Key _joinKey = Key('voice-room-join');
  static const Key _leaveKey = Key('voice-room-leave');
  static const Key _pressKey = Key('voice-room-ptt');
  static const Key _promptInputKey = Key('voice-room-prompt-input');
  static const Key _promptSendKey = Key('voice-room-prompt-send');
  static const Key _textInputKey = Key('voice-room-text-input');
  static const Key _textSendKey = Key('voice-room-text-send');
  static const Key _disconnectedKey = Key('voice-room-disconnected');

  final TextEditingController _promptController = TextEditingController();
  final TextEditingController _textController = TextEditingController();

  StreamSubscription<VoiceRoomEvent>? _subscription;
  VoiceRoomStatus? _status;
  bool _listenEnabled = false;
  String? _statusNotice;
  String? _notice;
  bool _loadingStatus = false;
  bool _joined = false;
  bool _busy = false;
  bool _promptBusy = false;
  Future<Uint8List?>? _recording;
  final List<_QueuedAudio> _queued = <_QueuedAudio>[];
  final List<String> _transcripts = <String>[];
  final List<String> _localTexts = <String>[];

  @override
  void initState() {
    super.initState();
    final stream = widget.stream;
    if (stream != null) {
      _subscription = stream.events.listen(_onEvent);
    }
    if (widget.loadStatus != null) {
      unawaited(_loadStatus());
    }
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    unawaited(widget.stream?.close());
    _promptController.dispose();
    _textController.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    final loader = widget.loadStatus;
    if (loader == null) return;
    setState(() {
      _loadingStatus = true;
      _statusNotice = null;
    });
    try {
      final status = await loader();
      if (!mounted) return;
      setState(() {
        _status = status;
        _listenEnabled = status.listenEnabled;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _statusNotice = switch (error.failure.code) {
          FailureCode.notFound => '无权访问该语音房（或不存在）。',
          FailureCode.unauthenticated => '需要重新登录后才能查看语音房。',
          _ => '读取房间状态失败；不会自动重试。',
        };
      });
    } on FormatException {
      if (!mounted) return;
      setState(() => _statusNotice = '房间状态响应无效；未做任何猜测。');
    } catch (_) {
      if (!mounted) return;
      setState(() => _statusNotice = '读取房间状态失败；不会自动重试。');
    } finally {
      if (mounted) setState(() => _loadingStatus = false);
    }
  }

  void _onEvent(VoiceRoomEvent event) {
    if (!mounted) return;
    switch (event) {
      case VoiceRoomReady():
        setState(() => _notice = null);
      case VoiceRoomStateChanged(:final state):
        setState(() => _joined = state == 'active');
      case VoiceRoomParticipants(:final participants):
        setState(() => _participantsOverride = participants);
      case VoiceRoomTranscript(:final role, :final text):
        setState(() {
          _transcripts.add('${role == 'ai' ? 'AI' : '旁白'}：$text');
          _notice = null;
        });
      case VoiceRoomSpeech(:final mime, :final text, :final bytes):
        _enqueueAudio(label: 'AI：$text', mime: mime, bytes: bytes);
      case VoiceRoomRelayedSpeech(:final fromAccountId, :final mime, :final bytes):
        _enqueueAudio(
          label: '群成员 $fromAccountId 的语音',
          mime: mime,
          bytes: bytes,
        );
      case VoiceRoomFailure(:final code):
        setState(() => _notice = _failureCopy(code));
      case VoiceRoomDisconnected():
        setState(() {
          _joined = false;
          _notice = '实时连接已断开；不会自动重连。';
        });
    }
  }

  List<VoiceRoomParticipant>? _participantsOverride;

  void _enqueueAudio({
    required String label,
    required String mime,
    required Uint8List bytes,
  }) {
    setState(() {
      _queued.add(
        _QueuedAudio(label: label, mime: mime, bytes: bytes),
      );
    });
  }

  static String _failureCopy(String code) => switch (code) {
    'rate_limited' => '点名太频繁：同一房间 10 秒内只能点名一次。',
    'model_unavailable' => '模型或语音暂不可用，未生成回复（不会伪造）。',
    'not_found' => '本群没有可点名的 AI，或你没有房间权限。',
    'not_joined' => '请先加入语音房。',
    'room_full' => '语音房人数已满。',
    'protocol_error' => '实时协议异常，连接已关闭（不会自动重连）。',
    _ => '操作失败（$code）；不会伪造结果。',
  };

  Future<void> _join() async {
    final stream = widget.stream;
    if (stream == null || _busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      if (!stream.isConnected) await stream.connect();
      await stream.joinRoom();
      if (!mounted) return;
      setState(() => _joined = true);
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _notice = switch (error.failure.code) {
          FailureCode.notFound => '无权加入该语音房（或不存在）。',
          _ => '加入语音房失败；不会自动重试。',
        };
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '加入语音房失败；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _leave() async {
    final stream = widget.stream;
    if (stream == null) return;
    try {
      await stream.leaveRoom();
      if (!mounted) return;
      setState(() => _joined = false);
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '离开语音房失败；连接状态未知。');
    }
  }

  void _startPress() {
    if (!_canSpeak || _recording != null) return;
    final record = widget.recordUtterance!;
    setState(() => _notice = null);
    _recording = record();
  }

  Future<void> _endPress() async {
    final recording = _recording;
    _recording = null;
    if (recording == null) return;
    final stream = widget.stream;
    if (stream == null) return;
    try {
      final bytes = await recording;
      if (!mounted) return;
      if (bytes == null || bytes.isEmpty) {
        setState(() => _notice = '未采集到语音。');
        return;
      }
      await stream.speak(bytes);
      if (!mounted) return;
      setState(() => _notice = null);
    } on FormatException {
      if (!mounted) return;
      setState(() => _notice = '这段语音不可用（需要 16k 单声道 WAV）。');
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '语音发送失败；不会自动重试。');
    }
  }

  Future<void> _promptAi() async {
    final stream = widget.stream;
    final text = _promptController.text.trim();
    if (stream == null || text.isEmpty || _promptBusy) return;
    if (text.length > VoiceRoomApi.maxPromptChars || _hasControl(text)) {
      setState(() => _notice = '提示词需为 1–200 字且不含控制字符。');
      return;
    }
    setState(() {
      _promptBusy = true;
      _notice = null;
    });
    try {
      await stream.promptAi(text);
      if (!mounted) return;
      _promptController.clear();
      setState(() {
        _transcripts.add('我点名：$text');
        _notice = '已点名 AI；语音需手动点播放。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '点名请求失败；不会自动重试。');
    } finally {
      if (mounted) setState(() => _promptBusy = false);
    }
  }

  Future<void> _play(_QueuedAudio item) async {
    final playAudio = widget.playAudio;
    if (playAudio == null) return;
    try {
      await playAudio(item.bytes, item.mime);
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '播放失败；没有重试。');
    }
  }

  Future<void> _toggleListen(bool enabled) async {
    final update = widget.updateListenEnabled;
    if (update == null) return;
    setState(() => _busy = true);
    try {
      final value = await update(enabled);
      if (!mounted) return;
      setState(() => _listenEnabled = value);
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _notice = switch (error.failure.code) {
          FailureCode.forbidden => '仅群主可以修改 AI 旁听开关。',
          FailureCode.notFound => '无权访问该语音房（或不存在）。',
          _ => '修改 AI 旁听开关失败；不会自动重试。',
        };
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '修改 AI 旁听开关失败；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _sendLocalText() {
    final text = _textController.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _localTexts.add(text);
      _textController.clear();
    });
  }

  bool get _canSpeak =>
      widget.stream != null &&
      widget.recordUtterance != null &&
      _joined &&
      !_busy;

  static bool _hasControl(String value) =>
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

  List<VoiceRoomParticipant> get _participants =>
      _participantsOverride ?? _status?.participants ?? const [];

  static String _joinedAt(DateTime value) => value.toUtc().toIso8601String();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final stream = widget.stream;
    final unbound = stream == null;
    return Scaffold(
      appBar: AppBar(title: const Text('群语音房')),
      // 单列滚动容器（非懒构建）：房间页内容有界，测试与可访问性都更直接。
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (unbound)
              const JyBanner(
                key: Key('voice-room-unbound'),
                message: '未接入实时连接（VoiceRoomStream 未注入）：加入、说话与点名暂不可用。',
                kind: JyBannerKind.info,
              ),
            if (widget.loadStatus == null)
              const JyBanner(
                key: Key('voice-room-status-unbound'),
                message: '未注入房间状态读取：房间状态与参与者暂不可用。',
                kind: JyBannerKind.info,
              ),
            if (_notice != null)
              JyBanner(
                key: const Key('voice-room-notice'),
                message: _notice!,
                kind: JyBannerKind.info,
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '房间状态',
                children: <Widget>[
                  if (_loadingStatus)
                    const ListTile(title: Text('读取中…'))
                  else if (_statusNotice != null)
                    ListTile(
                      key: const Key('voice-room-status-error'),
                      title: Text(_statusNotice!),
                    )
                  else if (_status != null)
                    Padding(
                      key: _statusKey,
                      padding: const EdgeInsets.all(JySpace.md),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            _status!.active ? '房间在线' : '房间已挂起（无人在线）',
                            key: const Key('voice-room-active'),
                            style: theme.textTheme.titleMedium,
                          ),
                          const SizedBox(height: JySpace.xs),
                          Text('模式：按住说话（push-to-talk）'),
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  'AI 旁听：${_listenEnabled ? '已开启' : '已关闭'}',
                                  key: const Key('voice-room-listen'),
                                ),
                              ),
                              if (widget.updateListenEnabled != null)
                                Switch(
                                  key: const Key('voice-room-listen-switch'),
                                  value: _listenEnabled,
                                  onChanged: _busy ? null : _toggleListen,
                                ),
                            ],
                          ),
                          const SizedBox(height: JySpace.xs),
                          Text(
                            '参与者（${_participants.length}）',
                            style: theme.textTheme.titleSmall,
                          ),
                          for (final participant in _participants)
                            Text(
                              '${participant.displayName}'
                              '${participant.muted ? '（已静音）' : ''}'
                              ' · ${_joinedAt(participant.joinedAt)}',
                            ),
                        ],
                      ),
                    )
                  else
                    const ListTile(title: Text('尚未读取房间状态')),
                ],
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '进出房间',
                footer: _joined
                    ? '已在房间内：按住下方按钮说一句话，松手发送。'
                    : '未加入：加入后才能说话或点名。',
                children: <Widget>[
                  ListTile(
                    title: const Text('加入语音房'),
                    trailing: FilledButton(
                      key: _joinKey,
                      onPressed: unbound || _joined || _busy ? null : _join,
                      child: const Text('加入'),
                    ),
                  ),
                  ListTile(
                    title: const Text('离开语音房'),
                    trailing: OutlinedButton(
                      key: _leaveKey,
                      onPressed: unbound || !_joined ? null : _leave,
                      child: const Text('离开'),
                    ),
                  ),
                  if (stream != null && !stream.isConnected && _joined)
                    const ListTile(
                      key: _disconnectedKey,
                      title: Text('实时连接已断开；不会自动重连。'),
                    ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '按住说话',
                footer: widget.playAudio == null
                    ? '未注入播放回调：收到语音只入列，不播放。'
                    : '收到语音不会自动播放；请在“待播放音频”里手动播放。',
                children: <Widget>[
                  Semantics(
                    button: true,
                    enabled: _canSpeak,
                    label: '按住说话',
                    child: GestureDetector(
                      key: _pressKey,
                      onTapDown: _canSpeak ? (_) => _startPress() : null,
                      onTapUp: _canSpeak ? (_) => unawaited(_endPress()) : null,
                      onTapCancel: _canSpeak ? () => _recording = null : null,
                      child: Container(
                        margin: const EdgeInsets.all(JySpace.md),
                        padding: const EdgeInsets.symmetric(
                          vertical: JySpace.lg,
                        ),
                        alignment: Alignment.center,
                        decoration: ShapeDecoration(
                          color: _canSpeak
                              ? palette.signalSoft
                              : palette.raised,
                          shape: JyShapes.rounded(JyRadius.md),
                        ),
                        child: Text(
                          _canSpeak ? '按住说话（松手发送）' : '按住说话（需先加入并注入采集回调）',
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '点名 AI 参与',
                footer: '点名会请求人格化回复与固定音色语音；音频需手动播放。',
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(JySpace.md),
                    child: TextField(
                      key: _promptInputKey,
                      controller: _promptController,
                      enabled: stream != null && _joined,
                      decoration: const InputDecoration(
                        labelText: '提示词（1–200 字）',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => unawaited(_promptAi()),
                    ),
                  ),
                  ListTile(
                    title: const Text('点名'),
                    trailing: FilledButton(
                      key: _promptSendKey,
                      onPressed: stream == null || !_joined || _promptBusy
                          ? null
                          : () => unawaited(_promptAi()),
                      child: Text(_promptBusy ? '点名中…' : '点名 AI'),
                    ),
                  ),
                  if (_transcripts.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.all(JySpace.md),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('转写', style: theme.textTheme.titleSmall),
                          for (final line in _transcripts) Text(line),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '待播放音频',
                footer: '本页绝不自动播放；每段都需手动点播放。',
                children: <Widget>[
                  if (_queued.isEmpty)
                    const ListTile(title: Text('暂无待播放语音'))
                  else
                    for (var index = 0; index < _queued.length; index++)
                      ListTile(
                        key: Key('voice-room-audio-$index'),
                        title: Text(_queued[index].label),
                        subtitle: Text(_queued[index].mime),
                        trailing: IconButton(
                          key: Key('voice-room-play-$index'),
                          tooltip: '播放这段语音',
                          onPressed: widget.playAudio == null
                              ? null
                              : () => unawaited(_play(_queued[index])),
                          icon: const Icon(Icons.play_arrow),
                        ),
                      ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              JyGroup(
                header: '文字伴聊（本地展示）',
                footer: '文字伴聊由消息页承载；这里只做本机展示，不写消息历史。',
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.all(JySpace.md),
                    child: TextField(
                      key: _textInputKey,
                      controller: _textController,
                      decoration: const InputDecoration(
                        labelText: '本地展示一句话（不发送）',
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _sendLocalText(),
                    ),
                  ),
                  ListTile(
                    title: const Text('加入本地展示'),
                    trailing: TextButton(
                      key: _textSendKey,
                      onPressed: _sendLocalText,
                      child: const Text('展示'),
                    ),
                  ),
                  for (final line in _localTexts)
                    ListTile(dense: true, title: Text(line)),
                ],
              ),
            ],
          ),
        ),
      );
  }
}
