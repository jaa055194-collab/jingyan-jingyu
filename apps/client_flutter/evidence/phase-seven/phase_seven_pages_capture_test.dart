/// 阶段七 After-only 页面捕获驱动（headless widget render）。
///
/// 本切片新增页面在基线不存在（基线不可达），故只在本树运行，不伪造 Before。
/// 所有宿主/媒体/网络/播放依赖均为 fake：不触网、不读真实账号、不启动原生
/// 麦克风/相机、不创建播放器、不发声、不落盘。
///
/// 视口 390 × 844 逻辑像素、DPR 1、浅色（生产 `buildAppTheme(light)`）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/voice/voice_call_screen.dart';
import 'package:client_flutter/features/voice/voice_workbench_launcher.dart';
import 'package:client_flutter/features/voice/voice_workbench_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_api.dart';
import 'package:client_flutter/net/voice_call_media_api.dart';
import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:client_flutter/net/voice_workbench_api.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _aiProfile = 'fixture-profile';
const _aiAccount = 'ai-fixture';

// ---------------------------------------------------------------------------
// 音色工作台 fake 数据
// ---------------------------------------------------------------------------

Map<String, Object?> _profileJson() => {
  'aiId': _aiProfile,
  'provider': 'doubao',
  'model': 'seed-tts-2.0',
  'voiceId': 'speaker-local-1',
  'params': const {'speed': 1.0, 'pitch': 0.0, 'volume': 1.0},
  'revision': 2,
  'consentRef': 'consent-fixture-1',
  'activatedAt': '2026-11-20T02:00:00.000Z',
  'pendingRevision': 3,
  'pendingParams': const {'speed': 1.35, 'pitch': -2.0},
};

VoiceProfileView _profile() =>
    VoiceProfileView.fromJson(_profileJson(), expectedAiId: _aiProfile);

VoiceConsentView _consent() => VoiceConsentView.fromJson({
  'consentRef': 'consent-fixture-1',
  'aiId': _aiProfile,
  'grantedBy': 'fixture-owner',
  'grantedAt': '2026-11-20T02:00:00.000Z',
  'scope': '本人或已授权声音；禁第三方、未成年人',
}, expectedAiId: _aiProfile);

VoiceConsentView _consentAgain() => _consent();

class _FakeWorkbenchApi implements VoiceWorkbenchApiContract {
  final List<String> events = <String>[];

  @override
  Future<VoiceProfileView> readProfile(String aiId) async {
    events.add('readProfile');
    return _profile();
  }

  @override
  Future<List<VoiceRevisionView>> readHistory(String aiId) async {
    events.add('readHistory');
    return [
      VoiceRevisionView.fromJson({
        'revision': 1,
        'params': const {'speed': 1.0},
        'createdAt': '2026-11-21T02:00:00.000Z',
      }),
      VoiceRevisionView.fromJson({
        'revision': 2,
        'params': const {'speed': 1.0, 'pitch': 0.0, 'volume': 1.0},
        'createdAt': '2026-11-22T02:00:00.000Z',
      }),
    ];
  }

  @override
  Future<List<VoiceConsentView>> readConsents(String aiId) async {
    events.add('readConsents');
    return [_consentAgain()];
  }

  @override
  Future<VoiceAccountVoicesView> readAccountVoices() async {
    events.add('readAccountVoices');
    return VoiceAccountVoicesView.fromJson({
      'provider': 'doubao',
      'available': false,
      'reason': 'vendor_list_unavailable',
      'voices': [
        {
          'provider': 'doubao',
          'model': 'seed-tts-2.0',
          'voiceId': 'speaker-local-1',
          'source': 'local-default',
        },
      ],
    });
  }

  @override
  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending = false,
  }) async {
    events.add(pending ? 'preview:pending' : 'preview:current');
    const bytes = <int>[
      0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00,
      0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03,
    ];
    return VoicePreviewView.fromJson({
      'mime': 'audio/mpeg',
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
      'dataBase64': base64Encode(bytes),
      'durationMs': 1200,
      'revision': pending ? 3 : 2,
    });
  }

  @override
  Future<VoiceProfileView> createProfile(
    String aiId, {
    required String provider,
    required String model,
    required String voiceId,
    required String consentRef,
    required String grantedBy,
    Map<String, Object?> params = const <String, Object?>{},
  }) async => throw UnimplementedError();

  @override
  Future<VoiceProfileView> stageParams(
    String aiId,
    Map<String, Object?> params,
  ) async => throw UnimplementedError();

  @override
  Future<VoiceProfileView> applyParams(String aiId) async =>
      throw UnimplementedError();

  @override
  Future<VoiceProfileView> rollback(String aiId, int revision) async =>
      throw UnimplementedError();

  @override
  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId) async =>
      throw UnimplementedError();

  @override
  Future<String> importSample(String aiId, VoiceSampleInput sample) async =>
      throw UnimplementedError();
}

class _RecordingPlayback {
  final List<(int, String)> calls = <(int, String)>[];

  Future<void> play(List<int> bytes, String mime) async {
    calls.add((bytes.length, mime));
  }
}

// ---------------------------------------------------------------------------
// 1v1 通话 fake
// ---------------------------------------------------------------------------

final DateTime _now = DateTime.utc(2026, 11, 30, 12);
DateTime _frozenNow() => _now;

VoiceControlFrame _frame(String type) => VoiceControlFrame(
  type: type,
  id: 'fixture-frame-$type',
  at: _now,
  payload: const <String, Object?>{},
);

const _mp3 = <int>[
  0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00,
  0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03,
];

class _FakeCallStream implements VoiceCallSessionStream {
  final _events = StreamController<VoiceCallStreamEvent>.broadcast();
  VoiceCallStreamStatus _status = VoiceCallStreamStatus.idle;

  @override
  Stream<VoiceCallStreamEvent> get events => _events.stream;

  @override
  VoiceCallStreamStatus get status => _status;

  @override
  bool get isConnected => _status == VoiceCallStreamStatus.connected;

  @override
  Future<VoiceCallStreamFailure?> connect() async {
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
    _status = VoiceCallStreamStatus.closed;
  }

  void emit(VoiceCallStreamEvent event) => _events.add(event);

  Future<void> dispose() => _events.close();
}

class _FakeCallHost implements VoiceCallHost {
  _FakeCallHost(this.stream);

  final _FakeCallStream stream;
  final List<String> actions = <String>[];

  VoiceCallSnapshot _snapshot(String callId, VoiceCallState state) =>
      VoiceCallSnapshot.fromJson({
        'callId': callId,
        'aiId': 'ai-fixture',
        'peerAccountId': 'fixture-owner',
        'state': state.name,
        'startedAt': _now.toIso8601String(),
        if (state != VoiceCallState.ringing)
          'answeredAt': _now.toIso8601String(),
      });

  @override
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) async {
    actions.add('create');
    return _snapshot(callId, VoiceCallState.active);
  }

  @override
  Future<VoiceCallSnapshot> readCall(String callId) async =>
      _snapshot(callId, VoiceCallState.active);

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) async =>
      _snapshot(callId, VoiceCallState.active);

  @override
  Future<VoiceCallSnapshot> endCall(String callId) async =>
      _snapshot(callId, VoiceCallState.ended);

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) async =>
      VoiceCallInterruption.fromJson({
        'llmCancelled': true,
        'ttsQueueEmpty': true,
        'playbackStopped': true,
        'truncated': true,
        'marker': '中途被打断',
      });

  @override
  VoiceCallSessionStream openStream(String callId) {
    actions.add('openStream');
    return stream;
  }
}

class _FakeCallMedia implements VoiceCallMediaPlatform {
  @override
  Stream<Uint8List> get utterances => const Stream<Uint8List>.empty();

  @override
  Future<VoiceCaptureStart> startCapture() async => VoiceCaptureStart.started;

  @override
  Future<void> stopCapture() async {}

  @override
  Future<VisionFrameCapture> captureVisionFrame() async =>
      VisionFrameUnavailable('fixture');

  @override
  Future<void> dispose() async {}
}

class _RecordingSpeech {
  final List<Uint8List> played = <Uint8List>[];
  int stopCalls = 0;

  Future<bool> play(Uint8List bytes) async {
    played.add(bytes);
    return true;
  }

  Future<void> stop() async {
    stopCalls += 1;
  }
}

// ---------------------------------------------------------------------------
// 工作台入口页 runtime（不初始化平台、不连宿主）
// ---------------------------------------------------------------------------

class _LauncherRuntime extends ClientRuntime {
  _LauncherRuntime() {
    connection = _NullConnection();
  }

  static const _ownedAi = <ShellOwnedAi>[
    ShellOwnedAi(accountId: _aiAccount, displayName: '小鲸', disabled: false),
  ];

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  bool get authenticated => true;
  @override
  bool get locked => false;
  @override
  bool get busy => false;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  List<ShellOwnedAi> get ownAiAccounts => _ownedAi;
}

class _NullConnection extends HostConnection {
  _NullConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');
}

// ---------------------------------------------------------------------------

void main() {
  testWidgets('capture phase-seven after-only voice pages', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('workbench', 'call', 'launcher'));
    expect(directory, isNotEmpty);

    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    final output = Directory(directory)..createSync(recursive: true);

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final boundary = GlobalKey();
    Future<void> pumpPage(Widget page) async {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(Brightness.light),
            home: page,
          ),
        ),
      );
    }

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      final painter =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        final pixels = await painter.toImage();
        try {
          expect((pixels.width, pixels.height), (390, 844));
          return await pixels.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          pixels.dispose();
        }
      });
      File('${output.path}/after-$name.png').writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    /// 活动态通话页有 1s 周期计时器，不能用 pumpAndSettle（永不 settle）。
    Future<void> pumpFrames([int count = 10]) async {
      for (var index = 0; index < count; index++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    switch (stage) {
      case 'workbench':
        final api = _FakeWorkbenchApi();
        final playback = _RecordingPlayback();
        await pumpPage(
          VoiceWorkbenchScreen(
            aiId: _aiProfile,
            api: api,
            previewPlayback: playback.play,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('voice-wb-profile')), findsOneWidget);
        expect(find.byKey(const Key('voice-wb-expiry-hint')), findsOneWidget);
        expect(find.textContaining('厂商到期/保活策略未知'), findsWidgets);
        expect(api.events.where((e) => e.startsWith('preview')), isEmpty);
        expect(playback.calls, isEmpty);
        await capture('workbench-profile');

        final previewButton = find.byKey(
          const Key('voice-wb-preview-current'),
        );
        await tester.scrollUntilVisible(
          previewButton,
          300,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 120,
        );
        await tester.pumpAndSettle();
        await tester.tap(previewButton);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('voice-wb-preview-pending')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('voice-wb-current-summary')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('voice-wb-pending-summary')),
          findsOneWidget,
        );
        expect(
          api.events.where((e) => e.startsWith('preview')).toSet(),
          {'preview:current', 'preview:pending'},
        );
        // 预览只生成摘要；未点播放，播放回调零调用。
        expect(playback.calls, isEmpty);
        await capture('workbench-ab');
      case 'call':
        final stream = _FakeCallStream();
        final host = _FakeCallHost(stream);
        final speech = _RecordingSpeech();
        await pumpPage(
          VoiceCallScreen(
            conversationId: 'conversation-fixture-direct',
            aiId: 'ai-fixture',
            host: host,
            media: _FakeCallMedia(),
            playSpeech: speech.play,
            stopSpeech: speech.stop,
            now: _frozenNow,
            callIdFactory: () => 'call-fixture-phase-seven',
          ),
        );
        await tester.pump();
        expect(find.byKey(const Key('voice-call-start')), findsOneWidget);
        // 无头 widget 测试：点生产按钮，但 host/media/播放全是内存 fake，
        // 不建立网络连接、不启动原生麦克风/相机、不产生任何声音。
        await tester.tap(find.byKey(const Key('voice-call-start')));
        await pumpFrames(12);
        expect(host.actions, containsAllInOrder(['create', 'openStream']));

        stream.emit(
          VoiceCallReadyEvent(
            _frame('ready'),
            callId: 'call-fixture-phase-seven',
            conversationId: 'conversation-fixture-direct',
            aiId: 'ai-fixture',
            state: 'active',
            provider: 'doubao',
            revision: '2',
          ),
        );
        stream.emit(
          VoiceCallTranscriptEvent(
            _frame('transcript'),
            role: VoiceCallTranscriptRole.user,
            text: '你好呀，今天过得怎么样？',
            seq: 1,
          ),
        );
        stream.emit(
          VoiceCallTranscriptEvent(
            _frame('transcript'),
            role: VoiceCallTranscriptRole.ai,
            text: '挺好的，刚在窗边看晚霞。你回家路上慢一点。',
            seq: 2,
          ),
        );
        stream.emit(
          VoiceCallSpeechEvent(
            _frame('speech'),
            seq: 2,
            mime: 'audio/mpeg',
            durationMs: 1200,
            text: '挺好的，刚在窗边看晚霞。你回家路上慢一点。',
            mouth: const <double>[0.2, 0.6, 0.4, 0.8, 0.3, 0.5],
            bytes: Uint8List.fromList(_mp3),
          ),
        );
        stream.emit(
          VoiceCallInterruptedEvent(
            _frame('interrupted'),
            seq: 2,
            marker: '中途被打断',
          ),
        );
        stream.emit(
          VoiceCallVisionEvent(
            _frame('vision'),
            enabled: true,
            summary: '画面里是一间有落地窗的客厅，傍晚光线偏暖。',
            evidence: 'visual_unverified',
          ),
        );
        await pumpFrames(10);
        expect(find.byKey(const Key('voice-call-status')), findsOneWidget);
        expect(find.byKey(const Key('voice-call-interrupt')), findsOneWidget);
        expect(find.byKey(const Key('voice-call-end')), findsOneWidget);
        expect(
          find.byKey(const Key('voice-call-vision-toggle')),
          findsOneWidget,
        );
        expect(find.textContaining('中途被打断'), findsWidgets);
        expect(find.textContaining('未经事实核验'), findsWidgets);
        // 播放回调只拿到内存字节（未接真实播放器）。
        expect(speech.played, hasLength(1));
        await capture('call-active');
        await stream.dispose();
      case 'launcher':
        final runtime = _LauncherRuntime();
        await pumpPage(VoiceWorkbenchLauncherScreen(model: runtime));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('voice-workbench-launcher-notice')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('voice-workbench-launcher-$_aiAccount')),
          findsOneWidget,
        );
        await capture('workbench-launcher');
        runtime.dispose();
    }

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
