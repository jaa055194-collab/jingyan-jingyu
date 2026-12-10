import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/voice_call_media_api.dart';
import '../../net/voice_call_stream.dart';
import '../../platform/voice_call_platform.dart';
import '../../ui/ui.dart';

/// 真实 1v1 语音通话页（阶段七，FR-32/33、AC-13）。
///
/// 状态机：`idle → preparing → ringing → active → ended`，失败态永远诚实
/// （unauthenticated / unavailable / unknown），不伪造接通、不伪造摘要。
///
/// 硬边界：
/// * 只有用户点“开始通话/接听”才建立连接与采集；不自动发声；
/// * 字幕（转写）只存在内存里，不写消息历史、不落盘；
/// * 原始音视频不落盘；下行音频只在内存里交给注入的播放回调；
/// * 断开后不自动重连，由用户显式重试；
/// * 结束由宿主生成摘要卡（kind=card），页面只展示 `summary` 元数据。
///
/// 依赖全部可注入：测试用 fake [VoiceCallHost]/[VoiceCallSessionStream]/
/// [VoiceCallMediaPlatform]/播放回调，不触网、不发声。
class VoiceCallScreen extends StatefulWidget {
  const VoiceCallScreen({
    super.key,
    required this.conversationId,
    required this.aiId,
    this.host,
    this.callId,
    this.media,
    this.playSpeech,
    this.stopSpeech,
    this.now,
    this.callIdFactory,
    this.ringTimeout = const Duration(seconds: 30),
    this.subtitlesInitiallyOn = true,
    this.visionInitiallyOn = true,
    this.localMode = false,
    this.onOpenModelAccess,
  });

  /// 摘要卡写入的会话（只用于说明与展示，不由此页写历史）。
  final String conversationId;

  /// AI 档案标识。
  final String aiId;

  /// 宿主动作；null = 未接线（诚实不可用）。
  final VoiceCallHost? host;

  /// 续接已存在的通话；null 表示由页面新建（`call-<微秒时间戳>`）。
  final String? callId;

  /// 原生采集/相机通道；null = 未接线（无上行语音与画面）。
  final VoiceCallMediaPlatform? media;

  /// 播放一句宿主合成音频；返回是否真的开始播放。
  final Future<bool> Function(Uint8List bytes)? playSpeech;

  /// 停止当前播放（结束/打断/收到新一句之前调用）。
  final Future<void> Function()? stopSpeech;

  /// 可注入时钟（测试用）。
  final DateTime Function()? now;

  /// 可注入 callId 生成器（结果必须满足 `validateId(kind: 'call')`）。
  final String Function()? callIdFactory;

  /// 30s 未接转未接来电（与宿主状态机一致）。
  final Duration ringTimeout;

  /// 字幕初始开关（默认开）。
  final bool subtitlesInitiallyOn;

  /// 视觉能力初始开关（默认开，但只按需抽帧）。
  final bool visionInitiallyOn;

  /// Direct-provider, route-lifetime call: no host summary and no vision UI.
  /// Existing host-backed callers keep the default false behavior.
  final bool localMode;

  /// Opens the guarded 模型接入 route from the budgetExhausted/modelUnavailable
  /// failure state. Null keeps that failure as honest text without an action.
  final VoidCallback? onOpenModelAccess;

  @override
  State<VoiceCallScreen> createState() => _VoiceCallScreenState();
}

/// 页面阶段。
enum _CallPhase { idle, preparing, ringing, active, ending, ended, failed }

/// 失败分类（诚实口径只有三类）。
enum _FailureKind { unauthenticated, unavailable, unknown }

class _CallFailure {
  const _CallFailure(this.kind, this.message, {this.modelBinding = false});

  final _FailureKind kind;
  final String message;

  /// True only for budgetExhausted/modelUnavailable, where checking the
  /// host's voice/model bindings is an actionable next step.
  final bool modelBinding;
}

class _SubtitleLine {
  const _SubtitleLine(this.role, this.text);

  /// `user`/`ai`/`system`。
  final String role;
  final String text;
}

class _VoiceCallScreenState extends State<VoiceCallScreen> {
  static const _unknownFailure = _CallFailure(
    _FailureKind.unknown,
    '通话未建立或结果未确认；不会自动重试。',
  );

  late bool _subtitlesOn;
  late bool _visionOn;

  _CallPhase _phase = _CallPhase.idle;
  _CallFailure? _failure;
  String? _notice;
  String? _callId;
  VoiceCallSnapshot? _call;
  VoiceCallSessionStream? _stream;
  StreamSubscription<VoiceCallStreamEvent>? _streamSub;
  StreamSubscription<Uint8List>? _utteranceSub;

  final List<_SubtitleLine> _subtitleLines = <_SubtitleLine>[];

  Timer? _ticker;
  Timer? _ringTimer;
  DateTime? _ringStartedAt;
  DateTime? _activeSince;
  DateTime? _endedAt;
  int _elapsedSeconds = 0;

  bool _busy = false;
  bool _captureStarted = false;
  bool _speechPlaying = false;
  int _speechEpoch = 0;
  List<double> _mouth = const <double>[];
  bool _visionBusy = false;

  String? _voiceProvider;
  String? _voiceRevision;
  String? _hostState;
  String? _visionSummary;
  String? _visionEvidence;
  bool? _visionHostEnabled;
  VoiceCallSummaryEvent? _summary;

  @override
  void initState() {
    super.initState();
    _subtitlesOn = widget.subtitlesInitiallyOn;
    _visionOn = widget.visionInitiallyOn && !widget.localMode;
    final initial = widget.callId;
    if (initial != null) {
      try {
        _callId = validateId(initial, kind: 'call');
      } on FormatException {
        _phase = _CallPhase.failed;
        _failure = const _CallFailure(
          _FailureKind.unknown,
          '通话标识无效：无法继续该通话；不会自动重试。',
        );
      }
    }
    final media = widget.media;
    if (media != null) {
      _utteranceSub = media.utterances.listen(_onUtterance);
    }
  }

  @override
  void dispose() {
    _ringTimer?.cancel();
    _ticker?.cancel();
    _utteranceSub?.cancel();
    _streamSub?.cancel();
    final stream = _stream;
    if (stream != null) {
      stream.close(1000, '页面关闭').ignore();
    }
    final media = widget.media;
    if (media != null) {
      media.stopCapture().ignore();
    }
    final stopper = widget.stopSpeech;
    if (stopper != null) {
      stopper().ignore();
    }
    super.dispose();
  }

  DateTime _now() => (widget.now ?? DateTime.now)();

  String get _displayConversationId => widget.conversationId;

  // ---- 生命周期动作 ----

  Future<void> _startCall() async {
    final host = widget.host;
    if (host == null || _busy) return;
    if (_phase != _CallPhase.idle && _phase != _CallPhase.failed) return;
    setState(() {
      _busy = true;
      _phase = _CallPhase.preparing;
      _failure = null;
      _notice = null;
      _summary = null;
      _call = null;
      _subtitleLines.clear();
      _speechPlaying = false;
      _mouth = const <double>[];
      _captureStarted = false;
      _visionSummary = null;
      _visionEvidence = null;
      _visionHostEnabled = null;
      _voiceProvider = null;
      _voiceRevision = null;
      _hostState = null;
      _elapsedSeconds = 0;
      _activeSince = null;
      _endedAt = null;
    });
    try {
      final VoiceCallSnapshot snapshot;
      final existing = _callId;
      if (existing != null) {
        snapshot = await host.readCall(existing);
      } else {
        snapshot = await host.createCall(
          callId: _newCallId(),
          aiId: widget.aiId,
        );
      }
      _call = snapshot;
      _callId = snapshot.callId;
      if (!mounted) return;
      final stream = host.openStream(snapshot.callId);
      _stream = stream;
      _streamSub = stream.events.listen(_onEvent);
      final failure = await stream.connect();
      if (!mounted) return;
      if (failure != null) {
        setState(() {
          _busy = false;
          _phase = _CallPhase.failed;
          _failure = _CallFailure(
            _mapStreamKind(failure.kind),
            failure.message,
          );
        });
        await _detachStream();
        return;
      }
      switch (snapshot.state) {
        case VoiceCallState.ringing:
          setState(() => _busy = false);
          _enterRinging();
        case VoiceCallState.active:
          // 用户显式点“开始通话”续接已接通通话：允许并开始采集。
          setState(() => _busy = false);
          _enterActive(autoCapture: true);
        case VoiceCallState.missed:
          setState(() => _busy = false);
          _finalizeEnded(notice: '该通话已转为未接来电；不会自动重试。');
        case VoiceCallState.ended:
          setState(() => _busy = false);
          _finalizeEnded(notice: '该通话已结束；不会自动重试。');
      }
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _phase = _CallPhase.failed;
        _failure = _mapFailure(error);
      });
      await _detachStream();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _phase = _CallPhase.failed;
        _failure = _unknownFailure;
      });
      await _detachStream();
    }
  }

  String _newCallId() {
    final custom = widget.callIdFactory;
    final raw = custom != null
        ? custom()
        : 'call-${_now().toUtc().microsecondsSinceEpoch}';
    return validateId(raw, kind: 'call');
  }

  Future<void> _answer() async {
    final host = widget.host;
    final callId = _callId;
    if (host == null || callId == null || _busy) return;
    if (_phase != _CallPhase.ringing) return;
    setState(() => _busy = true);
    final VoiceCallSnapshot answered;
    try {
      answered = await host.answerCall(callId);
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      if (error.failure.code == FailureCode.conflict) {
        _finalizeEnded(notice: '无法接听：通话已结束或 30 秒未接；不会自动重试。');
      } else {
        setState(() {
          _phase = _CallPhase.failed;
          _failure = _mapFailure(error);
        });
        await _detachStream();
      }
      return;
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _phase = _CallPhase.failed;
        _failure = _unknownFailure;
      });
      await _detachStream();
      return;
    }
    _call = answered;
    _callId = answered.callId;
    final stream = _stream;
    if (stream == null || !stream.isConnected) {
      if (!mounted) return;
      setState(() => _busy = false);
      _finalizeEnded(notice: '实时连接不可用，无法接听；不会自动重试。');
      return;
    }
    try {
      await stream.sendAnswer();
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy = false);
      _finalizeEnded(notice: '通话已接通，但实时连接已断开；不会自动重连。');
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    _enterActive(autoCapture: true);
  }

  Future<void> _endCall() async {
    if (_busy) return;
    if (_phase == _CallPhase.ending ||
        _phase == _CallPhase.ended ||
        _phase == _CallPhase.failed) {
      return;
    }
    final host = widget.host;
    final callId = _callId;
    setState(() {
      _busy = true;
      _phase = _CallPhase.ending;
    });
    await _stopCapture();
    await _stopSpeech();
    final stream = _stream;
    if (stream != null && stream.isConnected) {
      try {
        await stream.sendEnd();
      } catch (_) {
        // 实时连接已断：继续走 REST 结束，状态以宿主为准。
      }
    }
    var notice = _notice;
    if (host != null && callId != null) {
      try {
        final ended = await host.endCall(callId);
        _call = ended;
        _callId = ended.callId;
      } on HostRequestException catch (error) {
        notice = '${_mapFailure(error).message} 本页已停止通话，宿主状态以读取结果为准。';
      } catch (_) {
        notice = '宿主未确认结束：本页已停止通话，不会自动重试。';
      }
    }
    if (!mounted) return;
    setState(() => _busy = false);
    _finalizeEnded(notice: notice);
    if (stream != null) {
      try {
        await stream.close(1000, '通话结束');
      } catch (_) {
        // 已断开时 close 失败不影响页面。
      }
    }
  }

  Future<void> _interrupt() async {
    if (_phase != _CallPhase.active || _busy) return;
    setState(() => _busy = true);
    await _stopSpeech();
    var notice = '已打断当前发言；被截断的话会标记“中途被打断”。';
    final stream = _stream;
    final sent = stream != null && stream.isConnected;
    if (sent) {
      try {
        await stream.sendInterrupt();
      } catch (_) {
        notice = '打断请求未送达：实时连接已断开；不会自动重连。';
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _speechPlaying = false;
      _mouth = const <double>[];
      _notice = notice;
    });
  }

  /// 开关视觉：关闭时通知宿主（无数据体的 `call.vision`，best effort）。
  void _setVisionEnabled(bool value) {
    setState(() => _visionOn = value);
    if (value) return;
    final stream = _stream;
    if (_phase != _CallPhase.active || stream == null || !stream.isConnected) {
      return;
    }
    unawaited(
      stream.sendVisionDisabled().catchError((Object _) {
        if (!mounted) return;
        setState(() => _notice = '视觉关闭请求未送达：实时连接可能已断开。');
      }),
    );
  }

  Future<void> _sendVision() async {
    if (_phase != _CallPhase.active || _visionBusy) return;
    if (!_visionOn) {
      setState(() => _notice = '视觉已关闭：打开开关后才可按需抽帧。');
      return;
    }
    final media = widget.media;
    if (media == null) {
      setState(() => _notice = '相机通道未接线：无法抽取画面。');
      return;
    }
    final stream = _stream;
    if (stream == null || !stream.isConnected) {
      setState(() => _notice = '实时连接已断开：画面未发送；不会自动重连。');
      return;
    }
    setState(() {
      _visionBusy = true;
      _notice = null;
    });
    final capture = await media.captureVisionFrame();
    if (!mounted) return;
    switch (capture) {
      case VisionFrameCaptured():
        try {
          await stream.sendVision(
            capture.bytes,
            mime: capture.mime,
            longEdge: capture.longEdge,
          );
          if (!mounted) return;
          setState(() {
            _visionBusy = false;
            _notice = '已发送一帧脱敏画面，等待理解结果…';
          });
        } catch (_) {
          if (!mounted) return;
          setState(() {
            _visionBusy = false;
            _notice = '画面未发送：实时连接已断开。';
          });
        }
      case VisionFramePermissionDenied():
        setState(() {
          _visionBusy = false;
          _notice = '相机权限被拒绝：未发送任何画面。';
        });
      case VisionFrameUnavailable(reason: final reason):
        setState(() {
          _visionBusy = false;
          _notice = reason == 'timeout' ? '相机响应超时：未发送画面。' : '相机暂不可用：未发送画面。';
        });
    }
  }

  Future<void> _startCapture() async {
    final media = widget.media;
    if (media == null) {
      setState(() => _notice = '本机麦克风采集未接线：不会有上行语音，仅显示 AI 字幕。');
      return;
    }
    if (_captureStarted) return;
    final result = await media.startCapture();
    if (!mounted) return;
    switch (result) {
      case VoiceCaptureStart.started:
        setState(() {
          _captureStarted = true;
          _notice = null;
        });
      case VoiceCaptureStart.permissionDenied:
        setState(() => _notice = '麦克风权限被拒绝：未开始采集；可继续接听 AI 语音与字幕。');
      case VoiceCaptureStart.unavailable:
        setState(() => _notice = '麦克风采集暂不可用；可继续接听 AI 语音与字幕。');
    }
  }

  Future<void> _stopCapture() async {
    _captureStarted = false;
    final media = widget.media;
    if (media == null) return;
    try {
      await media.stopCapture();
    } catch (_) {
      // 原生停止失败不影响页面已结束的事实。
    }
  }

  Future<void> _stopSpeech() async {
    _speechEpoch++;
    _speechPlaying = false;
    _mouth = const <double>[];
    final stopper = widget.stopSpeech;
    if (stopper == null) return;
    try {
      await stopper();
    } catch (_) {
      // 播放槽停止失败不应阻断通话状态迁移。
    }
  }

  void _enterRinging() {
    _phase = _CallPhase.ringing;
    _ringStartedAt = _call?.startedAt.toUtc() ?? _now().toUtc();
    _armRingTimer();
    setState(() {});
  }

  void _armRingTimer() {
    _ringTimer?.cancel();
    final started = _ringStartedAt;
    if (started == null) return;
    final elapsed = _now().toUtc().difference(started);
    final remaining = widget.ringTimeout - elapsed;
    _ringTimer = Timer(
      remaining.isNegative ? Duration.zero : remaining,
      _onRingTimeout,
    );
  }

  Future<void> _onRingTimeout() async {
    if (!mounted || _phase != _CallPhase.ringing) return;
    final host = widget.host;
    final callId = _callId;
    var notice = '30 秒未接听：已停止等待，不会自动重试。';
    if (host != null && callId != null) {
      try {
        final latest = await host.readCall(callId);
        if (!mounted) return;
        _call = latest;
        _callId = latest.callId;
        if (latest.state == VoiceCallState.missed) {
          notice = '30 秒未接听：通话已转为未接来电；不会自动重试。';
        }
      } on HostRequestException catch (error) {
        notice = '${_mapFailure(error).message} 已停止等待，不会自动重试。';
      } catch (_) {
        notice = '30 秒未接听：宿主状态未确认；已停止等待，不会自动重试。';
      }
    }
    if (!mounted) return;
    _finalizeEnded(notice: notice);
  }

  void _enterActive({required bool autoCapture}) {
    _ringTimer?.cancel();
    _ringTimer = null;
    _activeSince = _now();
    _elapsedSeconds = _call?.durationUntil(_now()).inSeconds ?? 0;
    _phase = _CallPhase.active;
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _phase != _CallPhase.active) return;
      setState(() => _elapsedSeconds += 1);
    });
    setState(() {});
    if (autoCapture) {
      unawaited(_startCapture());
    } else if (!_captureStarted && widget.media != null) {
      setState(() {
        _notice = '宿主显示通话已接通；点“启用麦克风”开始上行语音。';
      });
    }
  }

  void _finalizeEnded({String? notice, VoiceCallSummaryEvent? summary}) {
    if (!mounted) return;
    _ringTimer?.cancel();
    _ringTimer = null;
    _ticker?.cancel();
    _ticker = null;
    _endedAt = _now();
    setState(() {
      _phase = _CallPhase.ended;
      if (notice != null) _notice = notice;
      if (summary != null) _summary = summary;
      _speechPlaying = false;
      _mouth = const <double>[];
    });
    unawaited(_stopCapture());
    unawaited(_stopSpeech());
  }

  Future<void> _resetToIdle() async {
    _ringTimer?.cancel();
    _ticker?.cancel();
    await _detachStream();
    await _stopCapture();
    await _stopSpeech();
    if (!mounted) return;
    setState(() {
      _phase = _CallPhase.idle;
      _busy = false;
      _failure = null;
      _notice = null;
      _summary = null;
      _call = null;
      _callId = widget.callId;
      _subtitleLines.clear();
      _speechPlaying = false;
      _mouth = const <double>[];
      _captureStarted = false;
      _visionSummary = null;
      _visionEvidence = null;
      _visionHostEnabled = null;
      _voiceProvider = null;
      _voiceRevision = null;
      _hostState = null;
      _elapsedSeconds = 0;
      _activeSince = null;
      _endedAt = null;
    });
  }

  Future<void> _detachStream() async {
    final sub = _streamSub;
    _streamSub = null;
    await sub?.cancel();
    final stream = _stream;
    _stream = null;
    if (stream != null) {
      try {
        await stream.close(1000, '页面重置');
      } catch (_) {
        // 已断开。
      }
    }
  }

  // ---- 事件处理 ----

  void _onEvent(VoiceCallStreamEvent event) {
    if (!mounted) return;
    switch (event) {
      case VoiceCallReadyEvent():
        _handleReady(event);
      case VoiceCallStateEvent():
        _handleState(event);
      case VoiceCallTranscriptEvent():
        _appendSubtitle(
          event.role == VoiceCallTranscriptRole.user ? 'user' : 'ai',
          event.text,
        );
      case VoiceCallSpeechEvent():
        _handleSpeech(event);
      case VoiceCallInterruptedEvent():
        _appendSubtitle('system', 'AI 发言被打断：${event.marker}');
        setState(() {
          _speechPlaying = false;
          _mouth = const <double>[];
        });
        unawaited(_stopSpeech());
      case VoiceCallVisionEvent():
        setState(() {
          _visionSummary = event.summary;
          _visionEvidence = event.evidence;
          _visionHostEnabled = event.enabled;
        });
      case VoiceCallSummaryEvent():
        _handleSummary(event);
      case VoiceCallErrorEvent():
        setState(() {
          _notice = '宿主返回错误（${event.code}）；通话不会自动重试。';
        });
      case VoiceCallPongEvent():
        break;
      case VoiceCallParticipantsEvent():
      case VoiceCallRoomSpeechEvent():
        // 1v1 页面不使用群语音房事件；严格解析后忽略，不渲染他人音频。
        break;
      case VoiceCallStreamClosedEvent():
        _handleClosed(event);
    }
  }

  void _handleReady(VoiceCallReadyEvent event) {
    setState(() {
      _voiceProvider = event.provider ?? _voiceProvider;
      _voiceRevision = event.revision ?? _voiceRevision;
      _hostState = event.state;
    });
    if (event.state == 'active' &&
        (_phase == _CallPhase.ringing || _phase == _CallPhase.preparing)) {
      _enterActive(autoCapture: false);
    } else if (event.state == 'missed') {
      _finalizeEnded(notice: '通话已转为未接来电；不会自动重试。');
    } else if (event.state == 'ended' && _phase != _CallPhase.ended) {
      _finalizeEnded(notice: '通话已结束；不会自动重试。');
    }
  }

  void _handleState(VoiceCallStateEvent event) {
    setState(() => _hostState = event.state);
    if (event.state == 'active' && _phase == _CallPhase.ringing) {
      _enterActive(autoCapture: false);
    } else if (event.state == 'ended' || event.state == 'missed') {
      if (_phase != _CallPhase.ended && _phase != _CallPhase.failed) {
        _finalizeEnded(
          notice: event.state == 'missed'
              ? '通话已转为未接来电；不会自动重试。'
              : '通话已结束；不会自动重试。',
        );
      }
    }
  }

  void _handleSpeech(VoiceCallSpeechEvent event) {
    if (_phase != _CallPhase.active) return;
    _appendSubtitle('ai', event.text);
    _speechPlaying = true;
    _mouth = event.mouth;
    final epoch = ++_speechEpoch;
    setState(() {});
    unawaited(_playSpeech(event, epoch));
  }

  Future<void> _playSpeech(VoiceCallSpeechEvent event, int epoch) async {
    final stopper = widget.stopSpeech;
    if (stopper != null) {
      try {
        await stopper();
      } catch (_) {
        // 新一句开始前先停旧语音；停不下来也要继续尝试播放。
      }
    }
    if (!mounted || _phase != _CallPhase.active || epoch != _speechEpoch) {
      return;
    }
    final player = widget.playSpeech;
    if (player == null) {
      setState(() {
        _speechPlaying = false;
        _notice = '本端声音播放未接线：只显示字幕，不会发声。';
      });
      return;
    }
    try {
      final started = await player(event.bytes);
      if (!mounted || epoch != _speechEpoch) return;
      setState(() {
        _speechPlaying = started;
        if (!started) _notice = '声音播放失败：只显示字幕。';
      });
    } catch (_) {
      if (!mounted || epoch != _speechEpoch) return;
      setState(() {
        _speechPlaying = false;
        _notice = '声音播放失败：只显示字幕。';
      });
    }
  }

  void _handleSummary(VoiceCallSummaryEvent event) {
    if (_phase == _CallPhase.ended || _phase == _CallPhase.ending) {
      setState(() => _summary = event);
      return;
    }
    _summary = event;
    _finalizeEnded(summary: event);
  }

  void _handleClosed(VoiceCallStreamClosedEvent event) {
    if (_phase == _CallPhase.ended ||
        _phase == _CallPhase.failed ||
        _phase == _CallPhase.idle) {
      return;
    }
    final String notice;
    if (event.protocolError) {
      notice = '实时连接因协议错误被关闭（${event.reason}）；不会自动重连。';
    } else if (event.byPeer) {
      notice = event.reason.isEmpty
          ? '与宿主的实时连接已断开；不会自动重连。'
          : '与宿主的实时连接已断开（${event.reason}）；不会自动重连。';
    } else {
      notice = '实时连接已关闭；不会自动重连。';
    }
    _finalizeEnded(notice: notice);
  }

  void _appendSubtitle(String role, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final capped = trimmed.length > 2000 ? trimmed.substring(0, 2000) : trimmed;
    if (_subtitleLines.isNotEmpty) {
      final last = _subtitleLines.last;
      if (last.role == role && last.text == capped) return;
    }
    setState(() {
      _subtitleLines.add(_SubtitleLine(role, capped));
      if (_subtitleLines.length > 50) _subtitleLines.removeAt(0);
    });
  }

  void _onUtterance(Uint8List wav) {
    if (!mounted || _phase != _CallPhase.active || !_captureStarted) return;
    final stream = _stream;
    if (stream == null || !stream.isConnected) {
      setState(() => _notice = '上行语音未发送：实时连接已断开。');
      return;
    }
    try {
      unawaited(
        stream.sendUtterance(wav).catchError((Object _) {
          if (!mounted) return;
          setState(() => _notice = '上行语音发送失败：实时连接可能已断开。');
        }),
      );
    } catch (_) {
      setState(() => _notice = '上行语音未发送：音频数据无效。');
    }
  }

  _CallFailure _mapFailure(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unauthenticated => const _CallFailure(
          _FailureKind.unauthenticated,
          '登录状态失效或未授权：无法建立通话；不会自动重试。',
        ),
        FailureCode.forbidden || FailureCode.notFound => const _CallFailure(
          _FailureKind.unknown,
          '通话不存在或无权访问；不会自动重试。',
        ),
        FailureCode.conflict => const _CallFailure(
          _FailureKind.unknown,
          '通话状态冲突（可能已结束或 30 秒未接）；不会自动重试。',
        ),
        FailureCode.invalidArgument => const _CallFailure(
          _FailureKind.unknown,
          '通话参数无效：请求未被接受。',
        ),
        FailureCode.rateLimited => const _CallFailure(
          _FailureKind.unavailable,
          '请求被限流：宿主暂不可用；不会自动重试。',
        ),
        FailureCode.budgetExhausted || FailureCode.modelUnavailable =>
          const _CallFailure(
            _FailureKind.unavailable,
            '宿主语音/模型能力暂不可用；不会自动重试。',
            modelBinding: true,
          ),
        FailureCode.internal || FailureCode.unavailable => const _CallFailure(
          _FailureKind.unavailable,
          '宿主暂不可用或响应未确认；不会自动重试。',
        ),
      };
    }
    if (error is VoiceCallStreamFailure) {
      return _CallFailure(_mapStreamKind(error.kind), error.message);
    }
    return _unknownFailure;
  }

  _FailureKind _mapStreamKind(VoiceCallStreamFailureKind kind) =>
      switch (kind) {
        VoiceCallStreamFailureKind.unauthenticated =>
          _FailureKind.unauthenticated,
        VoiceCallStreamFailureKind.unavailable => _FailureKind.unavailable,
        VoiceCallStreamFailureKind.unknown => _FailureKind.unknown,
      };

  // ---- 展示辅助 ----

  String _formatDuration(int seconds) {
    final safe = seconds < 0 ? 0 : seconds;
    final hours = safe ~/ 3600;
    final minutes = (safe % 3600) ~/ 60;
    final rest = safe % 60;
    final two = rest.toString().padLeft(2, '0');
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:$two';
    }
    return '${minutes.toString().padLeft(2, '0')}:$two';
  }

  int get _finalDurationSeconds {
    final call = _call;
    final answered = call?.answeredAt;
    if (answered != null) {
      final end = call!.endedAt ?? _endedAt;
      if (end != null) {
        final span = end.difference(answered);
        if (!span.isNegative) return span.inSeconds;
      }
    }
    final activeSince = _activeSince;
    final endedAt = _endedAt;
    if (activeSince != null && endedAt != null) {
      final span = endedAt.difference(activeSince);
      if (!span.isNegative) return span.inSeconds;
    }
    return _elapsedSeconds;
  }

  String _evidenceLabel(String evidence) => switch (evidence) {
    'visual_unverified' => '画面理解，未经事实核验',
    'unavailable' => '视觉理解暂不可用',
    _ => '证据等级未知',
  };

  String _stateLabel(String state) => switch (state) {
    'ringing' => '响铃中',
    'active' => '已接通',
    'missed' => '未接来电',
    'ended' => '已结束',
    _ => '未知',
  };

  String get _voiceLabel {
    final provider = _voiceProvider;
    final revision = _voiceRevision;
    if (provider == 'unavailable') {
      return '音色未配置（provider=unavailable）：仅文字/不可用';
    }
    return '音色：${provider ?? '未知'} · revision ${revision ?? '未知'}';
  }

  // ---- UI ----

  /// v3 页边距：窄屏 16、宽屏 24（详细规格 2.3）。
  static double _pagePadding(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= 720
      ? JySpace.pageWide
      : JySpace.pageNarrow;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('语音通话')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                _pagePadding(context),
                JySpace.xl,
                _pagePadding(context),
                JySpace.x3,
              ),
              children: <Widget>[
                _buildFocus(context),
                if (_notice != null) ...<Widget>[
                  const SizedBox(height: JySpace.lg),
                  JyBanner(
                    message: _notice!,
                    kind: JyBannerKind.info,
                    messageKey: const Key('voice-call-notice'),
                    onClose: () => setState(() => _notice = null),
                  ),
                ],
                const SizedBox(height: JySpace.lg),
                ..._buildPhaseContent(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 焦点：伙伴的轻量圆形形象预览（不是 3D 场景）+ 当前真实状态。
  ///
  /// 口型条只在本句真实音频事件（[VoiceCallSpeechEvent.mouth]）期间显示，
  /// 没有音频就静止；状态短句只来自真实 phase / 播放事件。
  Widget _buildFocus(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final bool active = _phase == _CallPhase.active;
    final bool speaking = active && _speechPlaying;
    final String state = switch (_phase) {
      _CallPhase.idle => '准备通话',
      _CallPhase.preparing => '正在连接',
      _CallPhase.ringing => '等待接听',
      _CallPhase.active =>
        speaking
            ? '正在说话'
            : _captureStarted
            ? '正在聆听'
            : '通话中',
      _CallPhase.ending => '正在结束',
      _CallPhase.ended => '已结束',
      _CallPhase.failed => '连接失败',
    };
    return Column(
      key: const Key('voice-call-status'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Center(
          child: Semantics(
            label: 'AI 伙伴',
            child: ExcludeSemantics(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const JyAvatar(label: 'AI', size: 104, kind: JyAvatarKind.ai),
                  if (speaking && _mouth.isNotEmpty) ...<Widget>[
                    const SizedBox(height: JySpace.sm),
                    KeyedSubtree(
                      key: const Key('voice-call-mouth'),
                      child: _MouthBars(levels: _mouth, color: palette.ember),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: JySpace.lg),
        Text(
          state,
          key: const Key('voice-call-phase'),
          textAlign: TextAlign.center,
          style: text.headlineSmall?.copyWith(color: palette.text1),
        ),
        const SizedBox(height: JySpace.xs),
        Text(
          'AI · ${widget.aiId}',
          textAlign: TextAlign.center,
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        if (active) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Text(
            _formatDuration(_elapsedSeconds),
            key: const Key('voice-call-timer'),
            textAlign: TextAlign.center,
            style: text.displaySmall?.copyWith(
              color: palette.signal,
              fontWeight: FontWeight.w500,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
        ],
        if (_phase == _CallPhase.ringing) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Text(
            '响铃中…',
            key: const Key('voice-call-ringing'),
            textAlign: TextAlign.center,
            style: text.bodyMedium?.copyWith(color: palette.ember),
          ),
        ],
        if (_phase == _CallPhase.ended) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Text(
            '已结束 · 时长 ${_formatDuration(_finalDurationSeconds)}',
            key: const Key('voice-call-ended'),
            textAlign: TextAlign.center,
            style: text.bodyMedium?.copyWith(color: palette.text1),
          ),
        ],
        if (_voiceProvider != null || _voiceRevision != null) ...<Widget>[
          const SizedBox(height: JySpace.xs),
          Text(
            _voiceLabel,
            key: const Key('voice-call-voice'),
            textAlign: TextAlign.center,
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ],
        if (_hostState != null)
          Text(
            '宿主状态：${_stateLabel(_hostState!)}',
            textAlign: TextAlign.center,
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        if (_displayConversationId.isNotEmpty)
          Text(
            widget.localMode
                ? '本机私聊：$_displayConversationId'
                : '摘要卡会话：$_displayConversationId',
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
      ],
    );
  }

  List<Widget> _buildPhaseContent(BuildContext context) {
    return switch (_phase) {
      _CallPhase.idle => _buildIdle(context),
      _CallPhase.preparing => <Widget>[
        const Center(child: JyBusyIndicator(label: '正在建立通话')),
        const SizedBox(height: JySpace.md),
        Text(
          '正在建立实时连接并等待接听；不会自动开始采集或播放。',
          key: const Key('voice-call-preparing'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text3),
        ),
      ],
      _CallPhase.ringing => _buildRinging(context),
      _CallPhase.active => _buildActive(context),
      _CallPhase.ending => <Widget>[
        const Center(child: JyBusyIndicator(label: '正在结束通话')),
      ],
      _CallPhase.ended => _buildEnded(context),
      _CallPhase.failed => _buildFailedActions(context),
    };
  }

  List<Widget> _buildIdle(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final media = widget.media;
    return <Widget>[
      Text(
        widget.localMode
            ? '本机直连 1v1 语音通话：手机直接连接你配置的 ASR、聊天与固定音色 TTS 服务；'
                  '只在点“开始通话”后采集，不自动发声，字幕与原始音视频不落盘。'
            : '1v1 语音通话：你说话 → AI 用固定音色回答。只在点“开始通话”后建立连接与采集；'
                  '不自动发声、不写消息历史，字幕只在内存显示，原始音视频不落盘。',
        style: text.bodyMedium?.copyWith(color: palette.text2),
      ),
      const SizedBox(height: JySpace.lg),
      if (widget.host == null) ...<Widget>[
        JyBanner(
          message: '当前入口未接线宿主连接：无法发起通话（需装配 VoiceCallHost）。',
          kind: JyBannerKind.info,
          messageKey: const Key('voice-call-unbound'),
        ),
        const SizedBox(height: JySpace.md),
      ],
      if (media == null) ...<Widget>[
        Text(
          '本机麦克风/相机通道未接线：通话可以建立，但不会有上行语音与画面。',
          key: const Key('voice-call-media-unbound'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        const SizedBox(height: JySpace.md),
      ],
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: FilledButton.icon(
          key: const Key('voice-call-start'),
          onPressed: widget.host == null || _busy ? null : _startCall,
          icon: const Icon(Icons.call_outlined),
          label: Text(_busy ? '正在准备…' : '开始通话'),
        ),
      ),
    ];
  }

  List<Widget> _buildRinging(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return <Widget>[
      Text(
        '等待你接听。30 秒未接将转为未接来电；接通前不会采集麦克风。',
        key: const Key('voice-call-ringing-help'),
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: palette.text3),
      ),
      const SizedBox(height: JySpace.lg),
      OverflowBar(
        alignment: MainAxisAlignment.center,
        spacing: JySpace.md,
        overflowSpacing: JySpace.sm,
        children: <Widget>[
          FilledButton.icon(
            key: const Key('voice-call-answer'),
            onPressed: _busy ? null : _answer,
            icon: const Icon(Icons.call),
            label: const Text('接听'),
          ),
          OutlinedButton.icon(
            key: const Key('voice-call-cancel'),
            onPressed: _busy ? null : _endCall,
            icon: const Icon(Icons.call_end),
            label: const Text('取消'),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildActive(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    return <Widget>[
      if (widget.localMode) ...<Widget>[
        Text(
          '本机直连 · ASR / 聊天 / 固定音色 TTS 不经过宿主',
          key: const Key('voice-call-local'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        const SizedBox(height: JySpace.md),
      ],
      _buildSpeakingRow(context),
      const SizedBox(height: JySpace.md),
      _buildControls(context),
      const SizedBox(height: JySpace.xxl),
      _buildSubtitlesCard(context),
      if (!widget.localMode) ...<Widget>[
        const SizedBox(height: JySpace.xxl),
        _buildVisionCard(context),
      ],
      const SizedBox(height: JySpace.lg),
      Text(
        '静音与扬声器切换未接线：本切片为半双工 VAD 通话，真机音频路由待验证。',
        key: const Key('voice-call-honest-controls'),
        style: text.bodySmall?.copyWith(color: palette.text3),
      ),
    ];
  }

  /// 主要控制保持少数：结束（危险主行动）、打断、按需启用麦克风。
  ///
  /// 静音/扬声器没有真实接线，因此不提供假开关，只在底部如实说明。
  Widget _buildControls(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final media = widget.media;
    return Wrap(
      spacing: JySpace.md,
      runSpacing: JySpace.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        FilledButton.icon(
          key: const Key('voice-call-end'),
          onPressed: _busy ? null : _endCall,
          icon: const Icon(Icons.call_end),
          style: FilledButton.styleFrom(
            backgroundColor: palette.danger,
            foregroundColor: palette.onDanger,
          ),
          label: const Text('结束通话'),
        ),
        OutlinedButton.icon(
          key: const Key('voice-call-interrupt'),
          onPressed: _busy ? null : _interrupt,
          icon: const Icon(Icons.stop_circle_outlined),
          label: const Text('打断'),
        ),
        if (!_captureStarted && media != null)
          OutlinedButton.icon(
            key: const Key('voice-call-enable-mic'),
            onPressed: _busy ? null : _startCapture,
            icon: const Icon(Icons.mic_none),
            label: const Text('启用麦克风'),
          ),
      ],
    );
  }

  Widget _buildSpeakingRow(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final (IconData icon, Color color, String label) = _speechPlaying
        ? (Icons.graphic_eq, palette.ember, 'AI 正在说话（仅本端播放）')
        : _captureStarted
        ? (Icons.mic, palette.signal, '正在聆听：自动分句，静音约 0.6 秒后发送')
        : (Icons.mic_off_outlined, palette.text3, '麦克风未启用');
    return Row(
      children: <Widget>[
        ExcludeSemantics(child: Icon(icon, size: 18, color: color)),
        const SizedBox(width: JySpace.sm),
        Expanded(
          child: Text(
            label,
            key: const Key('voice-call-speaking'),
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: color),
          ),
        ),
      ],
    );
  }

  Widget _buildSubtitlesCard(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final visible = _subtitleLines.length > 8
        ? _subtitleLines.sublist(_subtitleLines.length - 8)
        : _subtitleLines;
    return JySlab(
      key: const Key('voice-call-subtitles'),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.lg,
              JySpace.xs,
              JySpace.sm,
              0,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Semantics(
                    container: true,
                    header: true,
                    child: Text(
                      '实时字幕',
                      style: text.titleMedium?.copyWith(color: palette.text1),
                    ),
                  ),
                ),
                Switch(
                  key: const Key('voice-call-subtitles-toggle'),
                  value: _subtitlesOn,
                  onChanged: (value) => setState(() => _subtitlesOn = value),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.lg,
              0,
              JySpace.lg,
              JySpace.lg,
            ),
            child: _subtitlesOn
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      if (_subtitleLines.isEmpty)
                        Text(
                          '还没有字幕；说话后这里会显示本端转写。',
                          style: text.bodySmall?.copyWith(color: palette.text3),
                        )
                      else
                        for (final line in visible)
                          Padding(
                            padding: const EdgeInsets.only(bottom: JySpace.xs),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                SizedBox(
                                  width: 30,
                                  child: Text(
                                    switch (line.role) {
                                      'user' => '我',
                                      'ai' => 'AI',
                                      _ => '·',
                                    },
                                    style: text.bodySmall?.copyWith(
                                      color: palette.text3,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    line.text,
                                    style: text.bodyMedium,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      const SizedBox(height: JySpace.xs),
                      Text(
                        '字幕仅在内存显示，不写入消息历史、不落盘。',
                        key: const Key('voice-call-subtitles-note'),
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ],
                  )
                : Text(
                    '字幕已关闭（仅影响显示；通话、采集与播放不受影响）。',
                    key: const Key('voice-call-subtitles-off'),
                    style: text.bodySmall?.copyWith(color: palette.text3),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildVisionCard(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final media = widget.media;
    final summary = _visionSummary;
    final evidence = _visionEvidence;
    return JySlab(
      key: const Key('voice-call-vision'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Semantics(
                      container: true,
                      header: true,
                      child: Text(
                        '画面理解（按需）',
                        style: text.titleMedium?.copyWith(color: palette.text1),
                      ),
                    ),
                    Text(
                      '仅在你点“让她看”时抽 1 帧；本机已做人脸像素化与去元数据。',
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ),
              ),
              Switch(
                key: const Key('voice-call-vision-toggle'),
                value: _visionOn,
                onChanged: _setVisionEnabled,
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.tonalIcon(
              key: const Key('voice-call-vision-capture'),
              onPressed: _visionOn && !_visionBusy && media != null
                  ? _sendVision
                  : null,
              icon: const Icon(Icons.visibility_outlined),
              label: Text(_visionBusy ? '抓取中…' : '让她看'),
            ),
          ),
          if (!_visionOn) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Text(
              '视觉已关闭：纯语音仍可用。',
              key: const Key('voice-call-vision-off'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ],
          if (_visionHostEnabled == false) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Text(
              '宿主侧：视觉理解已关闭。',
              key: const Key('voice-call-vision-host-off'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ],
          if (summary != null) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Text(
              summary,
              key: const Key('voice-call-vision-summary'),
              style: text.bodyMedium,
            ),
          ],
          if (evidence != null) ...<Widget>[
            const SizedBox(height: JySpace.xs),
            Text(
              _evidenceLabel(evidence),
              key: const Key('voice-call-vision-evidence'),
              style: text.bodySmall?.copyWith(
                color: evidence == 'unavailable'
                    ? palette.warning
                    : palette.text3,
              ),
            ),
          ],
          if (summary == null && evidence == null) ...<Widget>[
            const SizedBox(height: JySpace.sm),
            Text(
              '画面描述只作临时上下文，不写消息历史、不进记忆。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildEnded(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final summary = _summary;
    return <Widget>[
      if (summary != null)
        JySlab(
          key: const Key('voice-call-summary'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Semantics(
                container: true,
                header: true,
                child: Text(
                  '通话摘要卡（宿主写入）',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
              const SizedBox(height: JySpace.sm),
              _summaryRow(context, '消息', summary.messageId),
              _summaryRow(
                context,
                '时长',
                _formatDuration(summary.durationMs ~/ 1000),
              ),
              _summaryRow(
                context,
                '话题',
                summary.topic.trim().isEmpty ? '无' : summary.topic,
              ),
              _summaryRow(
                context,
                '画面证据',
                _evidenceLabel(summary.visionEvidence),
              ),
              _summaryRow(
                context,
                '音色 revision',
                summary.voiceRevision ?? '未知',
              ),
              const SizedBox(height: JySpace.sm),
              Text(
                '摘要卡由宿主写入会话消息（kind=card）；本页不写历史、不落盘原始音视频。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ],
          ),
        )
      else
        JySlab(
          key: const Key('voice-call-summary-missing'),
          child: Text(
            widget.localMode
                ? '本机通话已结束；不生成宿主摘要卡，不写会话消息。'
                : _call?.answeredAt == null
                ? '未接通/已取消：不会生成通话摘要卡，也不伪造摘要。'
                : '宿主未返回摘要卡元数据：不伪造摘要。可到会话中确认是否已生成摘要卡。',
            style: text.bodyMedium,
          ),
        ),
      const SizedBox(height: JySpace.lg),
      if (widget.host != null)
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: OutlinedButton.icon(
            key: const Key('voice-call-restart'),
            onPressed: _busy ? null : _resetToIdle,
            icon: const Icon(Icons.refresh),
            label: const Text('重新开始'),
          ),
        ),
    ];
  }

  /// 失败态保留上下文（焦点区仍在），给「重新开始」和「返回」，不自动重试。
  List<Widget> _buildFailedActions(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final failure = _failure;
    return <Widget>[
      if (widget.host == null) ...<Widget>[
        JyBanner(
          message: '当前入口未接线宿主连接：无法发起通话（需装配 VoiceCallHost）。',
          kind: JyBannerKind.info,
          messageKey: const Key('voice-call-unbound'),
        ),
        const SizedBox(height: JySpace.md),
      ],
      if (failure != null) ...<Widget>[
        JyBanner(
          message: failure.message,
          kind: JyBannerKind.error,
          messageKey: Key('voice-call-${failure.kind.name}'),
        ),
        const SizedBox(height: JySpace.md),
        Text(
          '通话没有建立；上面的 AI、会话与失败原因都保留在这里。可以重新开始、或返回上一页。',
          key: const Key('voice-call-failure-context'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        if (failure.modelBinding && widget.onOpenModelAccess != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.xs),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                key: const Key('voice-call-open-model-access'),
                onPressed: widget.onOpenModelAccess,
                child: const Text('检查语音模型绑定'),
              ),
            ),
          ),
        const SizedBox(height: JySpace.md),
      ],
      Wrap(
        spacing: JySpace.md,
        runSpacing: JySpace.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          OutlinedButton.icon(
            key: const Key('voice-call-restart'),
            onPressed: _busy ? null : _resetToIdle,
            icon: const Icon(Icons.refresh),
            label: const Text('重新开始'),
          ),
          TextButton(
            key: const Key('voice-call-back'),
            onPressed: () => Navigator.of(context).maybePop(),
            child: const Text('返回'),
          ),
        ],
      ),
    ];
  }

  Widget _summaryRow(BuildContext context, String label, String value) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 84,
            child: Text(
              label,
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
          Expanded(child: Text(value, style: text.bodyMedium)),
        ],
      ),
    );
  }
}

/// 语义口型幅度的轻量条：只按本句真实 mouth 参数显示，不发声、不循环。
class _MouthBars extends StatelessWidget {
  const _MouthBars({required this.levels, required this.color});

  final List<double> levels;
  final Color color;

  /// 条数：真实值不足时按比例采样，不补造数据。
  static const int _bars = 7;

  @override
  Widget build(BuildContext context) {
    final sampled = <double>[
      for (var i = 0; i < _bars; i++)
        levels.isEmpty
            ? 0.1
            : levels[(i * levels.length ~/ _bars)
                  .clamp(0, levels.length - 1)
                  .toInt()],
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final level in sampled)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 3),
            child: SizedBox(
              width: 3,
              height: 6 + (level.clamp(0.0, 1.0) * 18),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: color.withValues(alpha: 0.75),
                  shape: const StadiumBorder(),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
