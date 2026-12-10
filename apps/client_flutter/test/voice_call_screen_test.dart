import 'dart:async';
import 'dart:typed_data';

import 'package:client_flutter/features/voice/voice_call_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_call_media_api.dart';
import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';
import 'package:client_flutter/ui/ui.dart' show JyAvatar, JySlab;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];

/// 固定时钟：widget 断言不依赖真实墙钟。
final DateTime _testTime = DateTime.utc(2026, 3, 1, 12);

DateTime _frozenNow() => _testTime;

Uint8List _jpegBytes() => Uint8List.fromList(_jpeg);

Uint8List _wavBytes() {
  final bytes = Uint8List(44 + 320);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVE'.codeUnits);
  return bytes;
}

VoiceControlFrame _frame(
  String type, [
  Map<String, Object?> payload = const <String, Object?>{},
]) => VoiceControlFrame(
  type: type,
  id: 'frame-1',
  at: DateTime.utc(2026, 3, 1, 12),
  payload: payload,
);

class _FakeStream implements VoiceCallSessionStream {
  final StreamController<VoiceCallStreamEvent> controller =
      StreamController<VoiceCallStreamEvent>.broadcast();

  final List<String> calls = <String>[];
  final List<Uint8List> utterances = <Uint8List>[];
  final List<(Uint8List, String, int)> visions = <(Uint8List, String, int)>[];

  VoiceCallStreamFailure? connectFailure;
  VoiceCallStreamStatus _status = VoiceCallStreamStatus.idle;
  bool _closed = false;
  int closeCalls = 0;

  @override
  Stream<VoiceCallStreamEvent> get events => controller.stream;

  @override
  VoiceCallStreamStatus get status => _status;

  @override
  bool get isConnected =>
      _status == VoiceCallStreamStatus.connected && !_closed;

  @override
  Future<VoiceCallStreamFailure?> connect() async {
    calls.add('connect');
    if (connectFailure != null) {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      return connectFailure;
    }
    _status = VoiceCallStreamStatus.connected;
    return null;
  }

  @override
  Future<void> sendAnswer() async {
    calls.add('answer');
  }

  @override
  Future<void> sendEnd() async {
    calls.add('end');
  }

  @override
  Future<void> sendInterrupt() async {
    calls.add('interrupt');
  }

  @override
  Future<void> sendPing() async {
    calls.add('ping');
  }

  @override
  Future<void> sendControl(String type, Map<String, Object?> payload) async {
    calls.add('control:$type');
  }

  @override
  Future<void> sendUtterance(Uint8List bytes, {String? mime}) async {
    calls.add('utterance');
    utterances.add(bytes);
  }

  @override
  Future<void> sendVision(
    Uint8List bytes, {
    String? mime,
    required int longEdge,
  }) async {
    calls.add('vision');
    visions.add((bytes, mime ?? 'image/jpeg', longEdge));
  }

  @override
  Future<void> sendVisionDisabled() async {
    calls.add('vision-disabled');
  }

  @override
  Future<void> close(int code, String reason) async {
    closeCalls += 1;
    _closed = true;
    _status = VoiceCallStreamStatus.closed;
  }

  void emit(VoiceCallStreamEvent event) {
    if (!controller.isClosed) controller.add(event);
  }
}

class _FakeHost implements VoiceCallHost {
  _FakeHost({DateTime? startedAt}) : startedAt = startedAt ?? _testTime;

  final DateTime startedAt;
  final List<String> actions = <String>[];
  final List<String> createdCallIds = <String>[];
  _FakeStream? stream;
  VoiceCallState state = VoiceCallState.ringing;

  /// 覆盖 failure：直接抛出的结构化失败。
  HostRequestException? createFailure;
  HostRequestException? answerFailure;

  /// readCall 的返回状态；null 时按 [state]。
  VoiceCallState? readState;
  String? lastCallId;

  VoiceCallSnapshot _snapshot(String callId, VoiceCallState currentState) {
    final answered = currentState == VoiceCallState.ringing
        ? null
        : startedAt.add(const Duration(seconds: 3));
    final ended =
        currentState == VoiceCallState.ended ||
            currentState == VoiceCallState.missed
        ? startedAt.add(const Duration(minutes: 1))
        : null;
    return VoiceCallSnapshot.fromJson({
      'callId': callId,
      'aiId': 'ai-1',
      'peerAccountId': 'acct-1',
      'state': currentState.name,
      'startedAt': startedAt.toIso8601String(),
      if (answered != null) 'answeredAt': answered.toIso8601String(),
      if (ended != null) 'endedAt': ended.toIso8601String(),
    });
  }

  @override
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) async {
    actions.add('create');
    createdCallIds.add(callId);
    lastCallId = callId;
    final failure = createFailure;
    if (failure != null) throw failure;
    state = VoiceCallState.ringing;
    return _snapshot(callId, VoiceCallState.ringing);
  }

  @override
  Future<VoiceCallSnapshot> readCall(String callId) async {
    actions.add('read');
    lastCallId = callId;
    return _snapshot(callId, readState ?? state);
  }

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) async {
    actions.add('answer');
    lastCallId = callId;
    final failure = answerFailure;
    if (failure != null) throw failure;
    state = VoiceCallState.active;
    return _snapshot(callId, VoiceCallState.active);
  }

  @override
  Future<VoiceCallSnapshot> endCall(String callId) async {
    actions.add('end');
    lastCallId = callId;
    state = VoiceCallState.ended;
    return _snapshot(callId, VoiceCallState.ended);
  }

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) async {
    actions.add('interrupt');
    lastCallId = callId;
    return VoiceCallInterruption.fromJson({
      'llmCancelled': true,
      'ttsQueueEmpty': true,
      'playbackStopped': true,
      'truncated': false,
      'marker': '中途被打断',
    });
  }

  @override
  VoiceCallSessionStream openStream(String callId) {
    actions.add('openStream');
    lastCallId = callId;
    final created = _FakeStream();
    stream = created;
    return created;
  }
}

class _FakeMedia implements VoiceCallMediaPlatform {
  final StreamController<Uint8List> controller =
      StreamController<Uint8List>.broadcast();
  VoiceCaptureStart startResult = VoiceCaptureStart.started;
  VisionFrameCapture visionResult = VisionFrameCaptured(
    bytes: _jpegBytes(),
    mime: 'image/jpeg',
    longEdge: 1280,
  );
  int startCalls = 0;
  int stopCalls = 0;
  int visionCalls = 0;

  @override
  Stream<Uint8List> get utterances => controller.stream;

  @override
  Future<VoiceCaptureStart> startCapture() async {
    startCalls += 1;
    return startResult;
  }

  @override
  Future<void> stopCapture() async {
    stopCalls += 1;
  }

  @override
  Future<VisionFrameCapture> captureVisionFrame() async {
    visionCalls += 1;
    return visionResult;
  }

  @override
  Future<void> dispose() async {
    await controller.close();
  }

  void emitUtterance(Uint8List bytes) {
    if (!controller.isClosed) controller.add(bytes);
  }
}

class _Recorder {
  final List<Uint8List> played = <Uint8List>[];
  int stopCalls = 0;
  bool playResult = true;
  Completer<void>? stopGate;
  Completer<bool>? playGate;

  Future<bool> play(Uint8List bytes) async {
    played.add(bytes);
    final gate = playGate;
    if (gate != null) return gate.future;
    return playResult;
  }

  Future<void> stop() async {
    stopCalls += 1;
    await stopGate?.future;
  }
}

Future<void> _pump(WidgetTester tester, Widget screen) async {
  // 高视口：通话页是可滚动长页，避免 ListView 懒构建让断言找不到控件。
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(420, 1800);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    MaterialApp(theme: ThemeData(useMaterial3: true), home: screen),
  );
  await tester.pump();
}

Future<void> _pumpFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

VoiceCallScreen _screen({
  required VoiceCallHost? host,
  _FakeMedia? media,
  _Recorder? recorder,
  String? callId,
  Duration ringTimeout = const Duration(seconds: 30),
  bool subtitlesInitiallyOn = true,
  bool visionInitiallyOn = true,
  bool localMode = false,
  VoidCallback? onOpenModelAccess,
}) => VoiceCallScreen(
  conversationId: 'conv-1',
  aiId: 'ai-1',
  host: host,
  callId: callId,
  media: media,
  playSpeech: recorder?.play,
  stopSpeech: recorder?.stop,
  now: _frozenNow,
  ringTimeout: ringTimeout,
  subtitlesInitiallyOn: subtitlesInitiallyOn,
  visionInitiallyOn: visionInitiallyOn,
  localMode: localMode,
  onOpenModelAccess: onOpenModelAccess,
);

Future<_FakeHost> _startCall(
  WidgetTester tester, {
  _FakeHost? host,
  _FakeMedia? media,
  _Recorder? recorder,
}) async {
  final target = host ?? _FakeHost();
  await _pump(tester, _screen(host: target, media: media, recorder: recorder));
  await tester.tap(find.byKey(const Key('voice-call-start')));
  await _pumpFrames(tester);
  return target;
}

Future<_FakeHost> _answerCall(
  WidgetTester tester, {
  _FakeHost? host,
  _FakeMedia? media,
  _Recorder? recorder,
}) async {
  final target = await _startCall(
    tester,
    host: host,
    media: media,
    recorder: recorder,
  );
  await tester.tap(find.byKey(const Key('voice-call-answer')));
  await _pumpFrames(tester);
  return target;
}

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('local mode hides vision and never claims a host summary', (
    tester,
  ) async {
    final media = _FakeMedia();
    await _pump(
      tester,
      _screen(
        host: _FakeHost(),
        media: media,
        recorder: _Recorder(),
        localMode: true,
      ),
    );
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const Key('voice-call-answer')));
    await _pumpFrames(tester);

    expect(find.textContaining('本机直连'), findsWidgets);
    expect(find.text('让她看'), findsNothing);
    expect(find.text('视觉理解'), findsNothing);
    await tester.tap(find.byKey(const Key('voice-call-end')));
    await _pumpFrames(tester);
    expect(find.textContaining('不生成宿主摘要卡'), findsWidgets);
    expect(media.visionCalls, 0);
  });

  testWidgets('unbound host is honest and the start button is disabled', (
    tester,
  ) async {
    await _pump(tester, _screen(host: null));
    expect(find.byKey(const Key('voice-call-unbound')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-media-unbound')), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('voice-call-start')),
    );
    expect(button.onPressed, isNull);
    await _dispose(tester);
  });

  testWidgets('nothing happens before the user starts the call', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _pump(tester, _screen(host: host, media: media, recorder: recorder));
    expect(host.actions, isEmpty);
    expect(media.startCalls, 0);
    expect(recorder.played, isEmpty);
    expect(find.byKey(const Key('voice-call-start')), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('start creates a call, connects and rings without capturing', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _pump(tester, _screen(host: host, media: media, recorder: recorder));
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);

    expect(host.actions, containsAllInOrder(['create', 'openStream']));
    expect(host.createdCallIds.single, startsWith('call-'));
    expect(validateId(host.createdCallIds.single, kind: 'call'), isNotEmpty);
    expect(host.stream!.calls, contains('connect'));
    expect(find.byKey(const Key('voice-call-answer')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-phase')), findsOneWidget);
    // 接通前不采集、不播放、不发语音。
    expect(media.startCalls, 0);
    expect(recorder.played, isEmpty);
    expect(host.stream!.utterances, isEmpty);
    await _dispose(tester);
  });

  testWidgets('answer starts capture and shows timer and subtitles', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _answerCall(tester, host: host, media: media, recorder: recorder);

    expect(host.actions, contains('answer'));
    expect(host.stream!.calls, contains('answer'));
    expect(media.startCalls, 1);
    expect(find.byKey(const Key('voice-call-timer')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-subtitles')), findsOneWidget);
    expect(recorder.played, isEmpty);

    await tester.pump(const Duration(seconds: 2));
    expect(find.text('00:02'), findsOneWidget);

    host.stream!.emit(
      VoiceCallTranscriptEvent(
        _frame('transcript'),
        role: VoiceCallTranscriptRole.user,
        text: '我这边说话',
        seq: 1,
      ),
    );
    await _pumpFrames(tester);
    expect(
      find.text('我这边说话'),
      findsOneWidget,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data)
          .join(' | '),
    );

    // 上行分句只在收到原生 WAV 后发送，且只在 active 阶段。
    media.emitUtterance(_wavBytes());
    await tester.pump();
    expect(host.stream!.utterances, hasLength(1));

    // 字幕开关只影响显示，不触发任何网络/播放/历史写入。
    await tester.tap(find.byKey(const Key('voice-call-subtitles-toggle')));
    await tester.pump();
    expect(find.text('我这边说话'), findsNothing);
    expect(find.byKey(const Key('voice-call-subtitles-off')), findsOneWidget);
    // 只有通话生命周期动作；没有任何消息/历史写入通道。
    expect(
      host.actions.every(
        (action) => const {
          'create',
          'read',
          'answer',
          'end',
          'interrupt',
          'openStream',
        }.contains(action),
      ),
      isTrue,
    );
    await _dispose(tester);
  });

  testWidgets('ready with unavailable voice is labelled honestly', (
    tester,
  ) async {
    final host = _FakeHost();
    await _answerCall(tester, host: host);
    host.stream!.emit(
      VoiceCallReadyEvent(
        _frame('ready'),
        callId: 'call-1',
        conversationId: 'conv-1',
        aiId: 'ai-1',
        state: 'active',
        provider: 'unavailable',
        revision: '0',
      ),
    );
    await _pumpFrames(tester);
    expect(find.textContaining('音色未配置'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('speech plays only when active and stops the previous line', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _pump(tester, _screen(host: host, media: media, recorder: recorder));
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    // 响铃阶段收到 speech 不播放（也不该有声音）。
    host.stream!.emit(
      VoiceCallSpeechEvent(
        _frame('speech'),
        seq: 1,
        mime: 'audio/mpeg',
        durationMs: 400,
        text: '不该播放',
        mouth: const <double>[0.2],
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
    );
    await _pumpFrames(tester);
    expect(recorder.played, isEmpty);

    await tester.tap(find.byKey(const Key('voice-call-answer')));
    await _pumpFrames(tester);
    host.stream!.emit(
      VoiceCallSpeechEvent(
        _frame('speech'),
        seq: 2,
        mime: 'audio/mpeg',
        durationMs: 500,
        text: '第一句',
        mouth: const <double>[0.2, 0.9],
        bytes: Uint8List.fromList([4, 5, 6]),
      ),
    );
    await _pumpFrames(tester);
    expect(recorder.played, hasLength(1));
    expect(recorder.played.single, [4, 5, 6]);
    expect(find.byKey(const Key('voice-call-speaking')), findsOneWidget);

    host.stream!.emit(
      VoiceCallSpeechEvent(
        _frame('speech'),
        seq: 3,
        mime: 'audio/mpeg',
        durationMs: 500,
        text: '第二句',
        mouth: const <double>[0.4],
        bytes: Uint8List.fromList([7, 8, 9]),
      ),
    );
    await _pumpFrames(tester);
    expect(recorder.played, hasLength(2));
    // 新一句前先停旧语音。
    expect(recorder.stopCalls, greaterThanOrEqualTo(2));
    expect(find.text('第一句'), findsOneWidget);
    expect(find.text('第二句'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('interrupt sends the frame, stops playback and is honest', (
    tester,
  ) async {
    final host = _FakeHost();
    final recorder = _Recorder();
    await _answerCall(tester, host: host, recorder: recorder);
    await tester.tap(find.byKey(const Key('voice-call-interrupt')));
    await _pumpFrames(tester);
    expect(host.stream!.calls, contains('interrupt'));
    expect(recorder.stopCalls, greaterThanOrEqualTo(1));
    expect(find.textContaining('已打断当前发言'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets(
    'interrupt during pre-play stop prevents stale audio from starting',
    (tester) async {
      final host = _FakeHost();
      final recorder = _Recorder()..stopGate = Completer<void>();
      await _answerCall(tester, host: host, recorder: recorder);
      host.stream!.emit(
        VoiceCallSpeechEvent(
          _frame('speech'),
          seq: 1,
          mime: 'audio/wav',
          durationMs: 100,
          text: 'stale speech',
          mouth: const <double>[],
          bytes: _wavBytes(),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('voice-call-interrupt')));
      recorder.stopGate!.complete();
      await _pumpFrames(tester);

      expect(recorder.played, isEmpty);
      expect(host.stream!.calls, contains('interrupt'));
      await _dispose(tester);
    },
  );

  testWidgets('interrupt invalidates a late player completion', (tester) async {
    final host = _FakeHost();
    final recorder = _Recorder()..playGate = Completer<bool>();
    await _answerCall(tester, host: host, recorder: recorder);
    host.stream!.emit(
      VoiceCallSpeechEvent(
        _frame('speech'),
        seq: 1,
        mime: 'audio/wav',
        durationMs: 100,
        text: 'stale completion',
        mouth: const <double>[],
        bytes: _wavBytes(),
      ),
    );
    await tester.pump();
    expect(recorder.played, hasLength(1));
    await tester.tap(find.byKey(const Key('voice-call-interrupt')));
    recorder.playGate!.complete(true);
    await _pumpFrames(tester);

    final speaking = tester.widget<Text>(
      find.byKey(const Key('voice-call-speaking')),
    );
    expect(speaking.data, isNot(contains('AI 正在说话')));
    await _dispose(tester);
  });

  testWidgets('vision capture sends one bounded JPEG with its long edge', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    await _answerCall(tester, host: host, media: media);

    // 关闭视觉后按钮不可用，并通知宿主关闭视觉（无数据体）。
    await tester.tap(find.byKey(const Key('voice-call-vision-toggle')));
    await _pumpFrames(tester);
    final disabled = tester.widget<FilledButton>(
      find.byKey(const Key('voice-call-vision-capture')),
    );
    expect(disabled.onPressed, isNull);
    expect(find.byKey(const Key('voice-call-vision-off')), findsOneWidget);
    expect(host.stream!.calls, contains('vision-disabled'));

    await tester.tap(find.byKey(const Key('voice-call-vision-toggle')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('voice-call-vision-capture')));
    await _pumpFrames(tester);
    expect(media.visionCalls, 1);
    expect(host.stream!.visions, hasLength(1));
    final (bytes, mime, longEdge) = host.stream!.visions.single;
    expect(bytes, _jpegBytes());
    expect(mime, 'image/jpeg');
    expect(longEdge, 1280);
    expect(find.textContaining('已发送一帧脱敏画面'), findsOneWidget);

    host.stream!.emit(
      VoiceCallVisionEvent(
        _frame('vision'),
        enabled: true,
        summary: '桌面上有一杯水',
        evidence: 'visual_unverified',
      ),
    );
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-vision-summary')), findsOneWidget);
    expect(find.text('画面理解，未经事实核验'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('permission denied vision is honest and sends nothing', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia()
      ..visionResult = const VisionFramePermissionDenied();
    await _answerCall(tester, host: host, media: media);
    await tester.tap(find.byKey(const Key('voice-call-vision-capture')));
    await _pumpFrames(tester);
    expect(host.stream!.visions, isEmpty);
    expect(find.textContaining('相机权限被拒绝'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('media permission denial keeps the call active but honest', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia()
      ..startResult = VoiceCaptureStart.permissionDenied;
    await _answerCall(tester, host: host, media: media);
    expect(media.startCalls, 1);
    expect(find.textContaining('麦克风权限被拒绝'), findsOneWidget);
    expect(find.byKey(const Key('voice-call-end')), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('ending stops capture and shows honest summary states', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _answerCall(tester, host: host, media: media, recorder: recorder);
    await tester.tap(find.byKey(const Key('voice-call-end')));
    await _pumpFrames(tester);

    expect(host.actions, contains('end'));
    expect(host.stream!.calls, contains('end'));
    expect(media.stopCalls, greaterThanOrEqualTo(1));
    expect(find.byKey(const Key('voice-call-ended')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-summary-missing')), findsOneWidget);

    // 宿主随后下发摘要卡元数据；页面只展示，不伪造、不写历史。
    host.stream!.emit(
      VoiceCallSummaryEvent(
        _frame('summary'),
        messageId: 'msg-1',
        durationMs: 65000,
        topic: '桌面',
        visionEvidence: 'visual_unverified',
        voiceRevision: '2',
      ),
    );
    await _pumpFrames(tester);
    expect(
      find.byKey(const Key('voice-call-summary')),
      findsOneWidget,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data)
          .join(' | '),
    );
    expect(find.textContaining('msg-1'), findsOneWidget);
    expect(find.textContaining('01:05'), findsOneWidget);
    expect(find.text('画面理解，未经事实核验'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('connection failure is classified honestly', (tester) async {
    final host = _FakeHost();
    final stream = _FakeStream()
      ..connectFailure = const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unauthenticated,
        '登录状态失效或未授权；不会自动重试。',
      );
    final failing = _FailingHost(host, stream);
    await _pump(
      tester,
      _screen(host: failing, media: _FakeMedia(), recorder: _Recorder()),
    );
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-unauthenticated')), findsOneWidget);
    expect(find.textContaining('不会自动重试'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('create failure is classified and never opens a stream', (
    tester,
  ) async {
    final host = _FakeHost()
      ..createFailure = const HostRequestException(
        Failure(FailureCode.unauthenticated, 'secret-upstream-detail'),
      );
    await _pump(tester, _screen(host: host, media: _FakeMedia()));
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-unauthenticated')), findsOneWidget);
    expect(find.textContaining('secret-upstream-detail'), findsNothing);
    expect(host.actions, isNot(contains('openStream')));
    await _dispose(tester);
  });

  testWidgets('peer disconnect ends the call honestly and stops capture', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    await _answerCall(tester, host: host, media: media);
    host.stream!.emit(
      const VoiceCallStreamClosedEvent(
        code: 1006,
        reason: '网络断开',
        byPeer: true,
        protocolError: false,
      ),
    );
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-ended')), findsOneWidget);
    expect(find.textContaining('不会自动重连'), findsOneWidget);
    expect(media.stopCalls, greaterThanOrEqualTo(1));
    await _dispose(tester);
  });

  testWidgets('ring timeout ends locally without capture or auto retry', (
    tester,
  ) async {
    final host = _FakeHost()..readState = VoiceCallState.missed;
    final media = _FakeMedia();
    await _startCall(tester, host: host, media: media);
    await tester.pump(const Duration(seconds: 31));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-ended')), findsOneWidget);
    expect(find.textContaining('未接来电'), findsWidgets);
    expect(media.startCalls, 0);
    await _dispose(tester);
  });

  testWidgets('subtitles start hidden when configured off', (tester) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    await _pump(
      tester,
      _screen(host: host, media: media, subtitlesInitiallyOn: false),
    );
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const Key('voice-call-answer')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-subtitles-off')), findsOneWidget);
    await _dispose(tester);
  });

  // ---- v3 视觉行为（批次 4）----

  testWidgets('focus is a round companion preview with short real states', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia();
    final recorder = _Recorder();
    await _pump(tester, _screen(host: host, media: media, recorder: recorder));
    // 焦点是普通圆形 AI 头像；焦点区是开放版面，不再包成整卡。
    expect(find.byType(JyAvatar), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('voice-call-status')),
        matching: find.byType(JySlab),
      ),
      findsNothing,
    );
    String phase() =>
        tester.widget<Text>(find.byKey(const Key('voice-call-phase'))).data!;
    expect(phase(), '准备通话');

    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(phase(), '等待接听');
    expect(find.byKey(const Key('voice-call-mouth')), findsNothing);

    await tester.tap(find.byKey(const Key('voice-call-answer')));
    await _pumpFrames(tester);
    expect(phase(), '正在聆听');

    // 口型条只由真实 speech 事件里的 mouth 参数驱动，没有音频就静止。
    host.stream!.emit(
      VoiceCallSpeechEvent(
        _frame('speech'),
        seq: 1,
        mime: 'audio/mpeg',
        durationMs: 300,
        text: '一句真实的回答',
        mouth: const <double>[0.3, 0.8, 0.4],
        bytes: Uint8List.fromList(<int>[1, 2, 3]),
      ),
    );
    await _pumpFrames(tester);
    expect(phase(), '正在说话');
    expect(find.byKey(const Key('voice-call-mouth')), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-call-interrupt')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-mouth')), findsNothing);
    await _dispose(tester);
  });

  testWidgets('failure keeps context and offers restart and back', (
    tester,
  ) async {
    final host = _FakeHost()
      ..createFailure = const HostRequestException(
        Failure(FailureCode.unavailable, 'secret-upstream-detail'),
      );
    await _pump(tester, _screen(host: host));
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-unavailable')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-failure-context')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-restart')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-back')), findsOneWidget);
    // 失败仍保留上下文：AI 与摘要卡会话没有被清空。
    expect(find.textContaining('AI · ai-1'), findsOneWidget);
    expect(find.textContaining('摘要卡会话：conv-1'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('model/budget failure offers 检查语音模型绑定 when injected', (
    tester,
  ) async {
    var opened = 0;
    final host = _FakeHost()
      ..createFailure = const HostRequestException(
        Failure(FailureCode.budgetExhausted, '预算已耗尽'),
      );
    await _pump(
      tester,
      _screen(host: host, onOpenModelAccess: () => opened++),
    );
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-unavailable')), findsOneWidget);
    expect(find.textContaining('宿主语音/模型能力暂不可用'), findsOneWidget);
    final action = find.byKey(const Key('voice-call-open-model-access'));
    expect(action, findsOneWidget);
    expect(find.text('检查语音模型绑定'), findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(opened, 1);
    await _dispose(tester);
  });

  testWidgets('model/budget failure without a callback keeps honest text '
      'only', (tester) async {
    final host = _FakeHost()
      ..createFailure = const HostRequestException(
        Failure(FailureCode.modelUnavailable, 'secret-upstream-detail'),
      );
    await _pump(tester, _screen(host: host));
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await _pumpFrames(tester);
    expect(find.byKey(const Key('voice-call-unavailable')), findsOneWidget);
    expect(find.textContaining('宿主语音/模型能力暂不可用'), findsOneWidget);
    expect(find.byKey(const Key('voice-call-open-model-access')), findsNothing);
    expect(find.text('检查语音模型绑定'), findsNothing);
    await _dispose(tester);
  });

  testWidgets('active controls stay few and never fake mute or speaker', (
    tester,
  ) async {
    final host = _FakeHost();
    final media = _FakeMedia()
      ..startResult = VoiceCaptureStart.permissionDenied;
    await _answerCall(tester, host: host, media: media);
    expect(find.byKey(const Key('voice-call-end')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-interrupt')), findsOneWidget);
    expect(find.byKey(const Key('voice-call-enable-mic')), findsOneWidget);
    // 未接线的静音/扬声器不提供假开关，只如实说明。
    expect(find.textContaining('静音与扬声器切换未接线'), findsOneWidget);
    await _dispose(tester);
  });
}

/// 用固定失败流替换 openStream，其余动作委托给 [_FakeHost]。
class _FailingHost implements VoiceCallHost {
  _FailingHost(this._inner, this._stream);

  final _FakeHost _inner;
  final _FakeStream _stream;

  @override
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) => _inner.createCall(callId: callId, aiId: aiId);

  @override
  Future<VoiceCallSnapshot> readCall(String callId) => _inner.readCall(callId);

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) =>
      _inner.answerCall(callId);

  @override
  Future<VoiceCallSnapshot> endCall(String callId) => _inner.endCall(callId);

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) =>
      _inner.interruptCall(callId);

  @override
  VoiceCallSessionStream openStream(String callId) {
    _inner.actions.add('openStream');
    _inner.lastCallId = callId;
    return _stream;
  }
}
