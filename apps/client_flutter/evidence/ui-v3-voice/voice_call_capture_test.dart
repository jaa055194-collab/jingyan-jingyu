// v3 voice pages screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 4: voice / call).
//
// Renders the real shell and the three real voice pages (call, call list and
// the on-device voice setup) from fake hosts and fake audio runtimes into PNG
// files. These are harness renders, not native-window or live-host evidence.
// Nothing runs unless CAPTURE_OUT is set, so a plain `flutter test` of this
// file reports one skipped test. Environment variables:
//
// * CAPTURE_OUT: absolute output directory (required).
// * CAPTURE_SCENARIO: a scenario name, a comma-separated list, or `all`.
// * CAPTURE_THEME: `light`, `dark` or `both` (the default).
// * CAPTURE_SIZE: `390x844`, `1280x960` or `both` (the default).
//
// Each render is written as `<scenario>-<size>-<theme>.png` at device pixel
// ratio 1 and reported on a `CAPTURE_PNG` line. Framework errors do not fail
// a render; each is printed on a `CAPTURE_EXCEPTION` line.
//
// The same file compiles and runs on the pre-change baseline (9b5a7e4, after
// batch 3) and on the batch-4 branch: it only uses WhaleChatApp, ClientRuntime
// and HostConnection from the app, the three pages' existing constructors, and
// the existing VoiceCallHost / VoiceCallSessionStream / VoiceCallMediaPlatform
// interfaces. Every fake is in memory: no network, no microphone, no sound and
// no persisted record is touched. The pages are pushed onto the shell's real
// Navigator, so the real theme, text scale and reduced-motion scope apply.
//
// Fonts: the app's FontManifest.json supplies the icon fonts under their own
// family names. msyh.ttc from the Windows fonts folder stands in for Ahem,
// Roboto, FlutterTest and every other family the rendered text asks for (the
// page is rendered again after a new family is registered), so Chinese text
// renders as on Windows; emoji families get seguiemj.ttf.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/voice/offline_voice_call_setup_screen.dart';
import 'package:client_flutter/features/voice/voice_call_list_screen.dart';
import 'package:client_flutter/features/voice/voice_call_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_call_api.dart';
import 'package:client_flutter/net/voice_call_media_api.dart';
import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';

const _imageKey = Key('ui-v3-voice-capture');

/// Viewports by name; renders use device pixel ratio 1.
const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

/// One state of the app: [build] makes the model, the app is pumped with it
/// and settled, then [act] (if given) drives the app and it settles again.
class CaptureScenario {
  const CaptureScenario(
    this.name,
    this.build, [
    this.act,
    this.sizes = const ['390x844', '1280x960'],
    this.themes = const ['light', 'dark'],
  ]);

  final String name;
  final CaptureModel Function() build;
  final Future<void> Function(WidgetTester tester, CaptureModel model)? act;

  /// Viewports this scenario is rendered at; the default is all of them.
  final Iterable<String> sizes;

  /// Themes this scenario is rendered in; the default is both.
  final Iterable<String> themes;
}

final DateTime _now = DateTime.utc(2026, 3, 1, 12);

const Map<String, Object?> _chatRecord = {
  'version': 1,
  'profileId': 'profile-capture',
  'personaText': '温和简短',
  'model': 'chat-model',
  'endpoint': 'https://provider.example/v1/chat/completions',
  'key': 'chat-secret-not-rendered',
};

const Map<String, Object?> _savedOpenAi = {
  'provider': 'openai',
  'asr': {
    'endpoint': 'https://provider.example/v1/audio/transcriptions',
    'model': 'whisper-1',
  },
  'tts': {
    'endpoint': 'https://provider.example/v1/audio/speech',
    'model': 'tts-1',
    'voice': 'jingyu-owner-voice',
    'format': 'wav',
    'sampleRate': 24000,
  },
};

const Map<String, Object?> _savedDoubao = {
  'provider': 'doubao',
  'asr': {
    'endpoint': 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_nostream',
    'resourceId': 'volc.bigasr.sauc.duration',
  },
  'tts': {
    'endpoint': 'wss://openspeech.bytedance.com/api/v3/tts/bidirection',
    'resourceId': 'volc.service_type.10029',
    'model': 'seed-tts-elem',
    'voice': 'zh_female_cancan_mars_bigtts',
    'format': 'wav',
    'sampleRate': 16000,
  },
};

const List<Map<String, Object?>> _callRows = [
  {
    'callId': 'call-1',
    'aiId': 'ai-1',
    'peerAccountId': 'acct-1',
    'state': 'ended',
    'startedAt': '2026-03-01T11:20:00.000Z',
    'answeredAt': '2026-03-01T11:20:04.000Z',
    'endedAt': '2026-03-01T11:27:31.000Z',
  },
  {
    'callId': 'call-2',
    'aiId': 'ai-1',
    'peerAccountId': 'acct-1',
    'state': 'missed',
    'startedAt': '2026-03-01T10:02:00.000Z',
    'endedAt': '2026-03-01T10:02:30.000Z',
  },
  {
    'callId': 'call-3',
    'aiId': 'ai-1',
    'peerAccountId': 'acct-1',
    'state': 'ringing',
    'startedAt': '2026-03-01T09:44:00.000Z',
  },
  {
    'callId': 'call-4',
    'aiId': 'ai-1',
    'peerAccountId': 'acct-1',
    'state': 'active',
    'startedAt': '2026-03-01T09:40:00.000Z',
    'answeredAt': '2026-03-01T09:40:03.000Z',
  },
];

List<VoiceCallView> _views() => [
  for (final row in _callRows) VoiceCallView.fromJson(row),
];

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<CaptureScenario> captureScenarios = [
  // 通话中：宿主已创建通话、实时连接已建立、等待接听（响铃）。
  CaptureScenario('call-ringing', () => _voiceModel(), _startRinging),
  // 通话中：正在连接（宿主 createCall 尚未返回；真实 loading，不是假动画）。
  CaptureScenario('call-connecting', () => _voiceModel(), (
    tester,
    model,
  ) async {
    final host = _FakeHost(hangOnCreate: true);
    await _push(tester, _callScreen(host: host));
    await _tapKey(tester, 'voice-call-start');
    await _settle(tester);
  }, const ['390x844']),
  // 通话中：已接听、麦克风已开，正在聆听（真实 VAD 采集状态）。
  CaptureScenario('call-listening', () => _voiceModel(), _startListening),
  // 通话中：AI 本句真实音频正在播放（口型条只由该句 mouth 参数驱动）。
  CaptureScenario('call-speaking', () => _voiceModel(), _startSpeaking),
  // 通话中：打断后回到聆听；页面没有真实暂停接口，因此不伪造「已暂停」。
  CaptureScenario('call-interrupted', () => _voiceModel(), _startInterrupted),
  // 通话中：连接失败，保留上下文并给重新开始/返回。
  CaptureScenario('call-failed', () => _voiceModel(), _startFailed),
  // 通话中：已结束 + 宿主摘要卡元数据（只展示，不伪造）。
  CaptureScenario('call-ended', () => _voiceModel(), _startEnded),
  // 200% 字号：状态、控制与字幕都要可达。
  CaptureScenario(
    'call-large',
    () => _voiceModel(fontScale: 2),
    _startListening,
    const ['390x844'],
  ),
  // 减少动效：同样的真实状态，无位移/循环装饰。
  CaptureScenario(
    'call-reduced',
    () => _voiceModel(reduceMotion: true),
    _startListening,
    const ['390x844'],
  ),
  // 通话列表：正常元数据列表（圆形头像 + 状态 + 真实时间 + 发丝线）。
  CaptureScenario('calls', () => _voiceModel(), _openCalls),
  // 通话列表：空。
  CaptureScenario('calls-empty', () => _voiceModel(), (tester, model) async {
    await _push(
      tester,
      VoiceCallListScreen(
        listCalls: ({
          String? status,
          required int limit,
          DateTime? before,
        }) async => <VoiceCallView>[],
      ),
    );
  }, const ['390x844']),
  // 通话列表：未接线宿主连接（诚实不可用）。
  CaptureScenario('calls-offline', () => _voiceModel(), (tester, model) async {
    await _push(tester, const VoiceCallListScreen());
  }, const ['390x844']),
  // 通话列表：读取失败的诚实状态（不含宿主原始错误）。
  CaptureScenario('calls-error', () => _voiceModel(), (tester, model) async {
    await _push(
      tester,
      VoiceCallListScreen(
        listCalls:
            ({String? status, required int limit, DateTime? before}) async {
              throw const HostRequestException(
                Failure(FailureCode.unavailable, 'capture fixture'),
              );
            },
      ),
    );
  }, const ['390x844']),
  // 通话列表：200% 字号。
  CaptureScenario(
    'calls-large',
    () => _voiceModel(fontScale: 2),
    _openCalls,
    const ['390x844'],
  ),
  // 通话列表：减少动效。
  CaptureScenario(
    'calls-reduced',
    () => _voiceModel(reduceMotion: true),
    _openCalls,
    const ['390x844'],
  ),
  // 本机语音设置：已保存的 OpenAI 兼容配置，分组显示真实参数。
  CaptureScenario('setup', () => _voiceModel(), _openSetup),
  // 本机语音设置：保存中（按钮防重复，显示正在保存）。
  CaptureScenario('setup-saving', () => _voiceModel(), (tester, model) async {
    final gate = Completer<void>();
    await _push(
      tester,
      OfflineVoiceCallSetupScreen(
        chatRecord: _chatRecord,
        savedRecord: _savedOpenAi,
        onSave: (asr, tts) => gate.future,
      ),
    );
    await _fillOpenAiKeys(tester);
    await _tapSave(tester);
    await _settle(tester);
  }, const ['390x844']),
  // 本机语音设置：保存失败，错误在附近、输入保留。
  CaptureScenario('setup-failed', () => _voiceModel(), (tester, model) async {
    await _push(
      tester,
      OfflineVoiceCallSetupScreen(
        chatRecord: _chatRecord,
        savedRecord: _savedOpenAi,
        onSave: (asr, tts) async {
          throw StateError('capture failure');
        },
      ),
    );
    await _fillOpenAiKeys(tester);
    await _tapSave(tester);
    await _settle(tester);
  }, const ['390x844']),
  // 本机语音设置：豆包（火山引擎）分组。
  CaptureScenario('setup-doubao', () => _voiceModel(), (tester, model) async {
    await _push(
      tester,
      OfflineVoiceCallSetupScreen(
        chatRecord: _chatRecord,
        savedRecord: _savedDoubao,
        onSave: (asr, tts) async {},
        onSaveDoubao: (config) async {},
      ),
    );
  }, const ['390x844']),
  // 本机语音设置：200% 字号。
  CaptureScenario(
    'setup-large',
    () => _voiceModel(fontScale: 2),
    _openSetup,
    const ['390x844'],
  ),
  // 本机语音设置：减少动效。
  CaptureScenario(
    'setup-reduced',
    () => _voiceModel(reduceMotion: true),
    _openSetup,
    const ['390x844'],
  ),
];

// ---- acts ------------------------------------------------------------------

/// 响铃：真实 host 返回 ringing，页面显示接听/取消。
Future<void> _startRinging(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost();
  await _push(tester, _callScreen(host: host));
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
}

Future<void> _startListening(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost();
  final media = _FakeMedia();
  final recorder = _Recorder();
  await _push(
    tester,
    _callScreen(host: host, media: media, recorder: recorder),
  );
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
  await _tapKey(tester, 'voice-call-answer');
  await _settle(tester);
}

Future<void> _startSpeaking(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost();
  final media = _FakeMedia();
  final recorder = _Recorder();
  await _push(
    tester,
    _callScreen(host: host, media: media, recorder: recorder),
  );
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
  await _tapKey(tester, 'voice-call-answer');
  await _settle(tester);
  host.stream!.emit(
    VoiceCallSpeechEvent(
      _frame('speech'),
      seq: 1,
      mime: 'audio/mpeg',
      durationMs: 1600,
      text: '今天风有点大，我把窗关小了一点。',
      mouth: const <double>[0.2, 0.7, 0.4, 0.9, 0.3, 0.6, 0.5],
      bytes: Uint8List.fromList(<int>[1, 2, 3, 4]),
    ),
  );
  await _settle(tester);
}

Future<void> _startInterrupted(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost();
  final media = _FakeMedia();
  final recorder = _Recorder();
  await _push(
    tester,
    _callScreen(host: host, media: media, recorder: recorder),
  );
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
  await _tapKey(tester, 'voice-call-answer');
  await _settle(tester);
  host.stream!.emit(
    VoiceCallSpeechEvent(
      _frame('speech'),
      seq: 1,
      mime: 'audio/mpeg',
      durationMs: 1600,
      text: '今天风有点大，我把窗关小了一点。',
      mouth: const <double>[0.2, 0.7, 0.4, 0.9, 0.3, 0.6, 0.5],
      bytes: Uint8List.fromList(<int>[1, 2, 3, 4]),
    ),
  );
  await _settle(tester);
  await _tapKey(tester, 'voice-call-interrupt');
  await _settle(tester);
}

Future<void> _startFailed(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost(
    connectFailure: const VoiceCallStreamFailure(
      VoiceCallStreamFailureKind.unauthenticated,
      '登录状态失效或未授权；无法建立通话；不会自动重试。',
    ),
  );
  await _push(tester, _callScreen(host: host));
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
}

Future<void> _startEnded(WidgetTester tester, CaptureModel model) async {
  final host = _FakeHost();
  final media = _FakeMedia();
  final recorder = _Recorder();
  await _push(
    tester,
    _callScreen(host: host, media: media, recorder: recorder),
  );
  await _tapKey(tester, 'voice-call-start');
  await _settle(tester);
  await _tapKey(tester, 'voice-call-answer');
  await _settle(tester);
  await _tapKey(tester, 'voice-call-end');
  await _settle(tester);
  host.stream!.emit(
    VoiceCallSummaryEvent(
      _frame('summary'),
      messageId: 'msg-capture-1',
      // 与快照 answeredAt→endedAt 的真实跨度一致，避免同一页两处时长矛盾。
      durationMs: 57000,
      topic: '窗边的风',
      visionEvidence: 'visual_unverified',
      voiceRevision: '2',
    ),
  );
  await _settle(tester);
}

Future<void> _openCalls(WidgetTester tester, CaptureModel model) async {
  final rows = _views();
  await _push(
    tester,
    VoiceCallListScreen(
      listCalls: ({
        String? status,
        required int limit,
        DateTime? before,
      }) async => rows,
    ),
  );
}

Future<void> _openSetup(WidgetTester tester, CaptureModel model) async {
  await _push(
    tester,
    OfflineVoiceCallSetupScreen(
      chatRecord: _chatRecord,
      savedRecord: _savedOpenAi,
      onSave: (asr, tts) async {},
    ),
  );
}

/// 填写两个密钥字段（只写入本机内存 controller，不落盘）。
Future<void> _fillOpenAiKeys(WidgetTester tester) async {
  await _enterField(tester, 'offline-voice-asr-key', 'capture-asr-key');
  await _enterField(tester, 'offline-voice-tts-key', 'capture-tts-key');
}

Future<void> _tapSave(WidgetTester tester) async {
  final save = find.byKey(const Key('offline-voice-save'));
  await _scrollPageUntil(tester, save);
  await tester.ensureVisible(save.last);
  await tester.pump();
  await tester.tap(save.last, warnIfMissed: false);
  await tester.pump();
}

/// 滚动最上层页面的 ListView（壳的下层列表还存在，不能用全局 Scrollable）。
Future<void> _scrollPageUntil(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 40; i++) {
    if (target.evaluate().isNotEmpty) break;
    await tester.drag(find.byType(ListView).last, const Offset(0, -280));
    await tester.pump();
  }
  await tester.pump();
}

// ---- shell + page helpers --------------------------------------------------

Widget _callScreen({
  required _FakeHost host,
  _FakeMedia? media,
  _Recorder? recorder,
}) => VoiceCallScreen(
  conversationId: 'conv-capture',
  aiId: 'ai-1',
  host: host,
  media: media,
  playSpeech: recorder?.play,
  stopSpeech: recorder?.stop,
  now: () => _now,
  callIdFactory: () => 'call-1',
);

/// 把真实页面压到壳的真实 Navigator 上（主题/字号/减少动效均继承壳）。
Future<void> _push(WidgetTester tester, Widget page) async {
  final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
  final pushed = navigator.push(MaterialPageRoute<void>(builder: (_) => page));
  unawaited(pushed);
  await _settle(tester);
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first, warnIfMissed: false);
  await tester.pump();
}

Future<void> _enterField(WidgetTester tester, String key, String text) async {
  final finder = find.byKey(Key(key));
  await _scrollPageUntil(tester, finder);
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing field $key');
    return;
  }
  await tester.ensureVisible(finder.last);
  await tester.pump();
  await tester.enterText(finder.last, text);
  await tester.pump();
}

VoiceControlFrame _frame(String type) => VoiceControlFrame(
  type: type,
  id: 'frame-1',
  at: _now,
  payload: const <String, Object?>{},
);

// ---- fake audio/host runtime ----------------------------------------------

class _FakeStream implements VoiceCallSessionStream {
  _FakeStream({this.connectFailure});

  final VoiceCallStreamFailure? connectFailure;
  final StreamController<VoiceCallStreamEvent> controller =
      StreamController<VoiceCallStreamEvent>.broadcast();
  VoiceCallStreamStatus _status = VoiceCallStreamStatus.idle;
  bool _closed = false;

  @override
  Stream<VoiceCallStreamEvent> get events => controller.stream;

  @override
  VoiceCallStreamStatus get status => _status;

  @override
  bool get isConnected =>
      _status == VoiceCallStreamStatus.connected && !_closed;

  @override
  Future<VoiceCallStreamFailure?> connect() async {
    final failure = connectFailure;
    if (failure != null) {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      return failure;
    }
    _status = VoiceCallStreamStatus.connected;
    return null;
  }

  @override
  Future<void> sendAnswer() async {}

  @override
  Future<void> sendEnd() async {}

  @override
  Future<void> sendInterrupt() async {}

  @override
  Future<void> sendPing() async {}

  @override
  Future<void> sendControl(String type, Map<String, Object?> payload) async {}

  @override
  Future<void> sendUtterance(Uint8List bytes, {String? mime}) async {}

  @override
  Future<void> sendVision(
    Uint8List bytes, {
    String? mime,
    required int longEdge,
  }) async {}

  @override
  Future<void> sendVisionDisabled() async {}

  @override
  Future<void> close(int code, String reason) async {
    _closed = true;
    _status = VoiceCallStreamStatus.closed;
  }

  void emit(VoiceCallStreamEvent event) {
    if (!controller.isClosed) controller.add(event);
  }
}

class _FakeHost implements VoiceCallHost {
  _FakeHost({this.hangOnCreate = false, this.connectFailure});

  final bool hangOnCreate;
  final VoiceCallStreamFailure? connectFailure;
  final DateTime startedAt = _now;
  final List<String> actions = <String>[];
  VoiceCallState state = VoiceCallState.ringing;
  _FakeStream? stream;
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
    lastCallId = callId;
    state = VoiceCallState.ringing;
    if (hangOnCreate) {
      // 真实的挂起：宿主尚未回应，页面停在「正在连接」。
      return Completer<VoiceCallSnapshot>().future;
    }
    return _snapshot(callId, VoiceCallState.ringing);
  }

  @override
  Future<VoiceCallSnapshot> readCall(String callId) async =>
      _snapshot(callId, state);

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) async {
    actions.add('answer');
    state = VoiceCallState.active;
    return _snapshot(callId, VoiceCallState.active);
  }

  @override
  Future<VoiceCallSnapshot> endCall(String callId) async {
    actions.add('end');
    state = VoiceCallState.ended;
    return _snapshot(callId, VoiceCallState.ended);
  }

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) async {
    actions.add('interrupt');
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
    final created = _FakeStream(connectFailure: connectFailure);
    stream = created;
    return created;
  }
}

class _FakeMedia implements VoiceCallMediaPlatform {
  final StreamController<Uint8List> controller =
      StreamController<Uint8List>.broadcast();

  @override
  Stream<Uint8List> get utterances => controller.stream;

  @override
  Future<VoiceCaptureStart> startCapture() async => VoiceCaptureStart.started;

  @override
  Future<void> stopCapture() async {}

  @override
  Future<VisionFrameCapture> captureVisionFrame() async => VisionFrameCaptured(
    bytes: Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0]),
    mime: 'image/jpeg',
    longEdge: 1280,
  );

  @override
  Future<void> dispose() async {
    await controller.close();
  }
}

class _Recorder {
  Future<bool> play(Uint8List bytes) async => true;

  Future<void> stop() async {}
}

/// The fake host transport: empty lists and no-op writes for the shell.
class _CaptureConnection extends HostConnection {
  _CaptureConnection()
    : super(Uri.parse('http://capture.invalid'), 'capture-token');

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async => const <Object?>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => const <String, Object?>{};
}

/// A signed-in runtime with a fixed host connection, a stable session epoch and
/// the v3 preferences the scenario needs. Nothing here touches real storage or
/// the network.
class CaptureModel extends ClientRuntime {
  CaptureModel({
    HostConnection? host,
    this.fontScale = 1,
    this.reduceMotion = false,
    this.themeMode = ThemeMode.light,
  }) : _host = host is _CaptureConnection ? host : null {
    connection = host;
  }

  final _CaptureConnection? _host;

  @override
  double fontScale;

  @override
  bool reduceMotion;

  @override
  ThemeMode themeMode;

  final Object _session = Object();
  final Object _unlocked = Object();

  @override
  bool get ready => true;

  @override
  bool get onboarded => true;

  @override
  bool get chatEntered => true;

  @override
  bool get online => true;

  @override
  String? get connectedAccountId => 'capture-owner';

  @override
  Object? get ownAiSessionContext => _session;

  @override
  Object? get ownAiDirectContext => _unlocked;

  Future<void> closeHost() async {
    await _host?.close();
  }
}

CaptureModel _voiceModel({double fontScale = 1, bool reduceMotion = false}) =>
    CaptureModel(
      host: _CaptureConnection(),
      fontScale: fontScale,
      reduceMotion: reduceMotion,
    );

void main() {
  final env = Platform.environment;
  final out = (env['CAPTURE_OUT'] ?? '').trim();
  if (out.isEmpty) {
    test('capture is off (set CAPTURE_OUT)', () {}, skip: true);
    return;
  }
  final unknown = <String>[];
  final names = _pick(env['CAPTURE_SCENARIO'], <String>[
    for (final scenario in captureScenarios) scenario.name,
  ], unknown);
  final sizes = _pick(env['CAPTURE_SIZE'], captureSizes.keys.toList(), unknown);
  final themes = _pick(env['CAPTURE_THEME'], captureThemes, unknown);
  debugPrint(
    'CAPTURE_PLAN scenarios=${names.join(',')} sizes=${sizes.join(',')} '
    'themes=${themes.join(',')} out=$out',
  );
  if (unknown.isNotEmpty || names.isEmpty || sizes.isEmpty || themes.isEmpty) {
    test('capture arguments', () {
      fail(
        'unknown value(s): ${unknown.join(', ')}; scenarios: '
        '${captureScenarios.map((scenario) => scenario.name).join(', ')}',
      );
    });
    return;
  }
  for (final scenario in captureScenarios) {
    if (!names.contains(scenario.name)) continue;
    for (final size in sizes) {
      if (!scenario.sizes.contains(size)) continue;
      for (final theme in themes) {
        if (!scenario.themes.contains(theme)) continue;
        testWidgets(
          'capture ${scenario.name} $size $theme',
          (tester) => _capture(tester, scenario, size, theme, out),
        );
      }
    }
  }
}

/// [raw] is empty, `all`, `both` or a comma-separated subset of [known].
List<String> _pick(String? raw, List<String> known, List<String> unknown) {
  final value = (raw ?? '').trim();
  if (value.isEmpty || value == 'all' || value == 'both') return known;
  final picked = <String>[];
  for (final part in value.split(',')) {
    final name = part.trim();
    if (name.isEmpty || picked.contains(name)) continue;
    if (known.contains(name)) {
      picked.add(name);
    } else {
      unknown.add(name);
    }
  }
  return picked;
}

String _firstLine(Object error) {
  final text = error.toString();
  final end = text.indexOf('\n');
  return (end < 0 ? text : text.substring(0, end)).trim();
}

Future<void> _capture(
  WidgetTester tester,
  CaptureScenario scenario,
  String size,
  String theme,
  String out,
) async {
  final file = '${scenario.name}-$size-$theme.png';
  final mode = theme == 'dark' ? ThemeMode.dark : ThemeMode.light;
  final errors = <String>[];
  final created = <CaptureModel>[];
  final onError = FlutterError.onError;
  final shadows = debugDisableShadows;
  final banner = WidgetsApp.debugAllowBannerOverride;
  FlutterError.onError = (details) =>
      errors.add(_firstLine(details.exceptionAsString()));
  debugDisableShadows = false;
  WidgetsApp.debugAllowBannerOverride = false;
  try {
    tester.view.physicalSize = captureSizes[size]!;
    tester.view.devicePixelRatio = 1;
    await _loadBaseFonts();
    created.add(await _render(tester, scenario, mode));
    final added = await _alias(_usedFamilies(tester));
    if (added.isNotEmpty) {
      debugPrint('CAPTURE_FONTS +${added.join(', ')} (rendering $file again)');
      errors.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      created.add(await _render(tester, scenario, mode));
    }
    await _writePng(tester, '$out${Platform.pathSeparator}$file', file);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    FlutterError.onError = onError;
    debugDisableShadows = shadows;
    WidgetsApp.debugAllowBannerOverride = banner;
    tester.view.reset();
    for (final model in created) {
      await model.closeHost();
    }
  }
  for (final error in errors) {
    debugPrint('CAPTURE_EXCEPTION $file: $error');
  }
}

Future<CaptureModel> _render(
  WidgetTester tester,
  CaptureScenario scenario,
  ThemeMode mode,
) async {
  final model = scenario.build()..themeMode = mode;
  await tester.pumpWidget(
    RepaintBoundary(
      key: _imageKey,
      child: WhaleChatApp(model: model),
    ),
  );
  await _settle(tester);
  final act = scenario.act;
  if (act != null) {
    await act(tester, model);
    await _settle(tester);
  }
  return model;
}

/// Fixed-length pumps: busy states and page transitions must finish without
/// waiting on a never-ending animation.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _writePng(WidgetTester tester, String path, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_imageKey),
  );
  final line = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final file = File(path)..parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      return 'CAPTURE_PNG $name ${image.width}x${image.height} '
          '${png.lengthInBytes}B ${_stats(raw!)}';
    } finally {
      image.dispose();
    }
  });
  debugPrint(line ?? 'CAPTURE_PNG $name failed');
}

/// Number of distinct colors, the most common one and its share of pixels.
String _stats(ByteData raw) {
  final pixels = raw.lengthInBytes ~/ 4;
  final counts = <int, int>{};
  for (var i = 0; i < pixels; i++) {
    final rgba = raw.getUint32(i * 4);
    counts[rgba] = (counts[rgba] ?? 0) + 1;
  }
  var top = 0;
  var topCount = 0;
  for (final entry in counts.entries) {
    if (entry.value > topCount) {
      top = entry.key;
      topCount = entry.value;
    }
  }
  final rgb = (top >> 8).toRadixString(16).padLeft(6, '0').toUpperCase();
  final share = pixels == 0 ? 0.0 : 100 * topCount / pixels;
  return 'colors=${counts.length} top=#$rgb ${share.toStringAsFixed(1)}%';
}

final Set<String> _families = {};
ByteData? _cjk;
ByteData? _emoji;
var _baseLoaded = false;

Future<void> _loadBaseFonts() async {
  if (_baseLoaded) return;
  _baseLoaded = true;
  final notes = <String>[];
  try {
    final manifest = json.decode(
      await rootBundle.loadString('FontManifest.json'),
    ) as List<dynamic>;
    for (final entry in manifest.cast<Map<String, dynamic>>()) {
      final family = entry['family'] as String;
      // Roboto is Latin-only in the bundled assets; leave it to the CJK alias
      // below so Material roles that name Roboto still render Chinese.
      if (family == 'Roboto') {
        notes.add('Roboto->msyh (bundled Latin font skipped)');
        continue;
      }
      final fonts = (entry['fonts'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final loader = FontLoader(family);
      for (final font in fonts) {
        loader.addFont(rootBundle.load(font['asset'] as String));
      }
      await loader.load();
      _families.add(family);
      notes.add('$family(${fonts.length})');
    }
  } on Object catch (error) {
    notes.add('FontManifest.json failed: ${_firstLine(error)}');
  }
  final dir = '${Platform.environment['WINDIR'] ?? 'C:/Windows'}/Fonts';
  _cjk = _readFont('$dir/msyh.ttc', notes);
  _emoji = _readFont('$dir/seguiemj.ttf', notes);
  notes.addAll(await _alias(const ['Ahem', 'Roboto', 'FlutterTest']));
  debugPrint('CAPTURE_FONTS ${notes.join(', ')}');
}

ByteData? _readFont(String path, List<String> notes) {
  final file = File(path);
  if (file.existsSync()) return ByteData.sublistView(file.readAsBytesSync());
  notes.add('missing $path');
  return null;
}

/// Registers a system font under every family in [families] that is not
/// loaded yet and returns what it registered. Package fonts missing from the
/// manifest are only reported: a text font cannot stand in for icons.
Future<List<String>> _alias(Iterable<String> families) async {
  final added = <String>[];
  for (final family in families) {
    if (!_families.add(family)) continue;
    if (family.startsWith('packages/')) {
      debugPrint('CAPTURE_FONTS missing package font $family');
      continue;
    }
    final emoji = family.toLowerCase().contains('emoji') && _emoji != null;
    final bytes = emoji ? _emoji : _cjk;
    if (bytes == null) continue;
    await (FontLoader(family)..addFont(Future.value(bytes))).load();
    added.add('$family=${emoji ? 'seguiemj' : 'msyh'}');
  }
  return added;
}

/// Font families (and fallbacks) of all laid-out text. Every span is walked,
/// including root spans without text of their own, whose style the children
/// inherit.
Set<String> _usedFamilies(WidgetTester tester) {
  final families = <String>{};
  void walk(InlineSpan? span) {
    if (span == null) return;
    final style = span.style;
    if (style != null) {
      final family = style.fontFamily;
      if (family != null) families.add(family);
      families.addAll(style.fontFamilyFallback ?? const <String>[]);
    }
    if (span is TextSpan) {
      for (final child in span.children ?? const <InlineSpan>[]) {
        walk(child);
      }
    }
  }

  for (final object in tester.allRenderObjects) {
    if (object is RenderParagraph) {
      walk(object.text);
    } else if (object is RenderEditable) {
      walk(object.text);
    }
  }
  return families;
}
