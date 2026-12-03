// v3 voice pages screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 4: group voice room, voice entry/settings and voice workbench).
//
// Renders the real shell and the real voice pages from fake dependencies into
// PNG files. These are harness renders, not native-window or live-host
// evidence. Nothing runs unless CAPTURE_OUT is set, so a plain `flutter test`
// of this file reports one skipped test. Environment variables:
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
// batch 3) and on the batch-4 branch: it only uses WhaleChatApp, ClientRuntime,
// HostConnection and the four page widgets, whose constructors already exist
// on the baseline. Host reads/writes come from in-memory fakes, so neither
// side reaches a real host, plays audio or stores bytes.
//
// Fonts: the app's FontManifest.json supplies the icon fonts under their own
// family names. msyh.ttc from the Windows fonts folder stands in for Ahem,
// Roboto, FlutterTest and every other family the rendered text asks for (the
// page is rendered again after a new family is registered), so Chinese text
// renders as on Windows; emoji families get seguiemj.ttf.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/voice/voice_room_screen.dart';
import 'package:client_flutter/features/voice/voice_screen.dart';
import 'package:client_flutter/features/voice/voice_workbench_launcher.dart';
import 'package:client_flutter/features/voice/voice_workbench_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_api.dart';
import 'package:client_flutter/net/voice_room_api.dart';
import 'package:client_flutter/net/voice_room_stream.dart';
import 'package:client_flutter/net/voice_workbench_api.dart';

const _imageKey = Key('ui-v3-voice-capture');

/// Viewports by name; renders use device pixel ratio 1.
const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

/// One state of the app: [build] makes the model, the app is pumped with it
/// and settled, then [act] (if given) pushes the real page and drives it.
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

const List<Map<String, Object?>> _participantRows = [
  {
    'accountId': 'acct-linwu',
    'displayName': '林雾',
    'joinedAt': '2026-11-30T12:00:00.000Z',
    'muted': false,
  },
  {
    'accountId': 'acct-azhe',
    'displayName': '阿哲',
    'joinedAt': '2026-11-30T12:03:00.000Z',
    'muted': true,
  },
  {
    'accountId': 'acct-aqing',
    'displayName': '阿青',
    'joinedAt': '2026-11-30T12:05:00.000Z',
    'muted': false,
  },
];

Map<String, Object?> _profileJson({
  String aiId = 'ai_capture',
  int revision = 2,
  bool pending = true,
  Map<String, Object?> params = const {'speed': 1.0, 'pitch': 0, 'volume': 1.0},
}) => {
  'aiId': aiId,
  'provider': 'minimax',
  'model': 'speech-01',
  'voiceId': 'v-100',
  'params': params,
  'revision': revision,
  'consentRef': 'consent-1',
  'activatedAt': '2026-01-01T00:00:00.000Z',
  if (pending) 'pendingRevision': revision + 1,
  if (pending) 'pendingParams': {'speed': 1.4},
};

VoiceProfileView _voiceProfile() =>
    VoiceProfileView.fromJson(_profileJson(), expectedAiId: 'ai_capture');

Map<String, Object?> _consentJson({String ref = 'consent-1'}) => {
  'consentRef': ref,
  'aiId': 'ai_capture',
  'grantedBy': 'owner',
  'grantedAt': '2026-01-01T00:00:00.000Z',
  'scope': '本人或已授权声音；禁第三方、未成年人',
};

VoiceConsentView _consent({String ref = 'consent-1'}) =>
    VoiceConsentView.fromJson(
      _consentJson(ref: ref),
      expectedAiId: 'ai_capture',
    );

VoiceRevisionView _revision(int revision, Map<String, Object?> params) =>
    VoiceRevisionView.fromJson({
      'revision': revision,
      'params': params,
      'createdAt': '2026-01-0${revision}T00:00:00.000Z',
    });

VoiceAccountVoicesView _voices() => VoiceAccountVoicesView.fromJson({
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

const _previewBytes = <int>[0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00];

Map<String, Object?> _previewJson({int revision = 2}) => {
  'mime': 'audio/mpeg',
  'size': _previewBytes.length,
  'sha256': '87973f7d595a77769677b80a26e65454f24091308f9008685afb0af8472689b8',
  'dataBase64': base64Encode(_previewBytes),
  'durationMs': 1200,
  'revision': revision,
};

/// 320 PCM 样本的最小 WAV；仅用于断言“收到语音只入列”，不播放。
Uint8List _wav() {
  final pcm = Uint8List.fromList(
    List<int>.generate(320, (index) => index % 256),
  );
  Uint8List u32(int value) =>
      (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List();
  return (BytesBuilder()
        ..add(const [0x52, 0x49, 0x46, 0x46])
        ..add(u32(36 + pcm.length))
        ..add(const [0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20])
        ..add(u32(16))
        ..add(const [1, 0, 1, 0])
        ..add(u32(16000))
        ..add(u32(32000))
        ..add(const [2, 0, 16, 0, 0x64, 0x61, 0x74, 0x61])
        ..add(u32(pcm.length))
        ..add(pcm))
      .takeBytes();
}

VoiceRoomStatus _roomStatus({
  bool active = true,
  bool listenEnabled = true,
  List<Map<String, Object?>> participants = _participantRows,
}) => VoiceRoomStatus.fromJson({
  'active': active,
  'mode': 'push-to-talk',
  'listenEnabled': listenEnabled,
  'participants': participants,
});

/// 最小房内实时会话：事件由场景显式发出，不连网、不播放。
class _FakeStream extends VoiceRoomStream {
  _FakeStream()
    : super(
        base: Uri.parse('http://capture.invalid'),
        accessToken: 'capture-token',
        conversationId: 'group-capture',
      );

  final StreamController<VoiceRoomEvent> _events =
      StreamController<VoiceRoomEvent>.broadcast();
  bool connected = false;

  @override
  Stream<VoiceRoomEvent> get events => _events.stream;

  @override
  bool get isConnected => connected;

  @override
  Future<void> connect() async {
    connected = true;
  }

  @override
  Future<void> joinRoom() async {}

  @override
  Future<void> leaveRoom() async {}

  @override
  Future<void> speak(Uint8List wav, {String mime = 'audio/wav'}) async {}

  @override
  Future<void> promptAi(String text) async {}

  @override
  Future<void> close() async {
    if (!_events.isClosed) await _events.close();
  }

  void emit(VoiceRoomEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

/// 正常/加载失败的工作台 fake：不发网络、不播放、不落盘。
class _CaptureWorkbenchApi implements VoiceWorkbenchApiContract {
  _CaptureWorkbenchApi({this.failRead = false});

  final bool failRead;

  @override
  Future<VoiceProfileView> readProfile(String aiId) async {
    if (failRead) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, 'capture fixture'),
      );
    }
    return _voiceProfile();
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
  }) async => _voiceProfile();

  @override
  Future<List<VoiceRevisionView>> readHistory(String aiId) async => [
    _revision(1, const {'speed': 0.8}),
    _revision(2, const {'speed': 1.0, 'pitch': 0, 'volume': 1.0}),
  ];

  @override
  Future<VoiceProfileView> stageParams(
    String aiId,
    Map<String, Object?> params,
  ) async => _voiceProfile();

  @override
  Future<VoiceProfileView> applyParams(String aiId) async => _voiceProfile();

  @override
  Future<VoiceProfileView> rollback(String aiId, int revision) async =>
      _voiceProfile();

  @override
  Future<List<VoiceConsentView>> readConsents(String aiId) async => [
    _consent(),
  ];

  @override
  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId) async =>
      VoiceWorkbenchDeleteResult.fromJson({
        'deleted': true,
        'consents': [_consentJson()],
      }, expectedAiId: aiId);

  @override
  Future<String> importSample(String aiId, VoiceSampleInput sample) async =>
      'sample-capture';

  @override
  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending = false,
  }) async =>
      VoicePreviewView.fromJson(_previewJson(revision: pending ? 3 : 2));

  @override
  Future<VoiceAccountVoicesView> readAccountVoices() async => _voices();
}

/// 读取一直不返回：用于“加载中”截图；不创建任何计时器。
class _LoadingWorkbenchApi implements VoiceWorkbenchApiContract {
  final Completer<VoiceProfileView> _pending = Completer<VoiceProfileView>();

  @override
  Future<VoiceProfileView> readProfile(String aiId) => _pending.future;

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
  Future<List<VoiceRevisionView>> readHistory(String aiId) async =>
      const <VoiceRevisionView>[];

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
  Future<List<VoiceConsentView>> readConsents(String aiId) async =>
      const <VoiceConsentView>[];

  @override
  Future<VoiceWorkbenchDeleteResult> deleteProfile(String aiId) async =>
      throw UnimplementedError();

  @override
  Future<String> importSample(String aiId, VoiceSampleInput sample) async =>
      throw UnimplementedError();

  @override
  Future<VoicePreviewView> preview(
    String aiId, {
    required String text,
    bool pending = false,
  }) async => throw UnimplementedError();

  @override
  Future<VoiceAccountVoicesView> readAccountVoices() async =>
      throw UnimplementedError();
}

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<CaptureScenario> captureScenarios = [
  // 语音房：真实房间与成员，加入后的正常状态。
  CaptureScenario('room', _model, _openRoom),
  // 语音房：真实播放调用期间的发言人焦点（无播放就静止）。
  CaptureScenario('room-speaking', _model, _openRoomSpeaking, const [
    '390x844',
  ]),
  // 语音房：空房间。
  CaptureScenario('room-empty', _model, _openRoomEmpty, const ['390x844']),
  // 语音房：未接入实时连接与状态读取。
  CaptureScenario('room-offline', _model, _openRoomOffline, const ['390x844']),
  // 语音房：状态读取被拒绝。
  CaptureScenario('room-error', _model, _openRoomError, const ['390x844']),
  // 200% 字号。
  CaptureScenario('room-large', () => _model(fontScale: 2), _openRoom, const [
    '390x844',
  ]),
  // 减少动效。
  CaptureScenario(
    'room-reduced',
    () => _model(reduceMotion: true),
    _openRoom,
    const ['390x844'],
  ),
  // 语音工作台入口：本人 AI 的 Telegram 式列表。
  CaptureScenario('voice-entry', _model, _openVoiceEntry),
  // 入口空状态。
  CaptureScenario(
    'voice-entry-empty',
    () => _model(ownAis: const <ShellOwnedAi>[]),
    _openVoiceEntry,
    const ['390x844'],
  ),
  // 语音设置/档案：读取成功后的开放信息列表。
  CaptureScenario('voice-profile', _model, _openVoiceProfile),
  // 语音设置/档案：宿主返回不存在。
  CaptureScenario(
    'voice-profile-missing',
    _model,
    _openVoiceProfileMissing,
    const ['390x844'],
  ),
  // 音色工作台：已读取档案（首屏焦点与参数）。
  CaptureScenario('workbench', _model, _openWorkbench),
  // 音色工作台：滚动到试听分区并生成当前试听摘要。
  CaptureScenario('workbench-preview', _model, _openWorkbenchPreview, const [
    '390x844',
  ]),
  // 音色工作台：加载中。
  CaptureScenario('workbench-loading', _model, _openWorkbenchLoading, const [
    '390x844',
  ]),
  // 音色工作台：读取失败。
  CaptureScenario('workbench-failed', _model, _openWorkbenchFailed, const [
    '390x844',
  ]),
  // 音色工作台：未接线。
  CaptureScenario('workbench-unwired', _model, _openWorkbenchUnwired, const [
    '390x844',
  ]),
  // 200% 字号。
  CaptureScenario(
    'workbench-large',
    () => _model(fontScale: 2),
    _openWorkbench,
    const ['390x844'],
  ),
  // 减少动效。
  CaptureScenario(
    'workbench-reduced',
    () => _model(reduceMotion: true),
    _openWorkbench,
    const ['390x844'],
  ),
];

CaptureModel _model({
  double fontScale = 1,
  bool reduceMotion = false,
  List<ShellOwnedAi> ownAis = _ownAis,
}) =>
    CaptureModel(fontScale: fontScale, reduceMotion: reduceMotion)
      ..ownAiList = ownAis;

const List<ShellOwnedAi> _ownAis = [
  ShellOwnedAi(accountId: 'acct-xiaojing', displayName: '小鲸', disabled: false),
  ShellOwnedAi(accountId: 'acct-linwu', displayName: '林雾', disabled: false),
  ShellOwnedAi(accountId: 'acct-disabled', displayName: '已停用', disabled: true),
];

/// A signed-in runtime with fixed in-memory data and the v3 preferences the
/// scenario needs. Nothing here touches real storage or the network.
class CaptureModel extends ClientRuntime {
  CaptureModel({
    this.fontScale = 1,
    this.reduceMotion = false,
    this.themeMode = ThemeMode.light,
  });

  @override
  double fontScale;

  @override
  bool reduceMotion;

  @override
  ThemeMode themeMode;

  /// 入口页的本人 AI 列表；由场景写入。
  List<ShellOwnedAi> ownAiList = const <ShellOwnedAi>[];

  @override
  List<ShellOwnedAi> get ownAiAccounts => ownAiList;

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
}

// ---- 页面打开与驱动 ---------------------------------------------------------

/// Pushes the real page as a route inside the real shell's Navigator.
Future<void> _pushPage(WidgetTester tester, Widget page) async {
  final scaffold = find.byType(Scaffold);
  if (scaffold.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no shell Scaffold to push from');
    return;
  }
  unawaited(
    Navigator.of(tester.element(scaffold.first))
        .push(MaterialPageRoute<void>(builder: (_) => page)),
  );
  await _settle(tester);
}

VoiceRoomScreen _roomPage({
  VoiceRoomStream? stream,
  Future<VoiceRoomStatus> Function()? loadStatus,
  Future<Uint8List?> Function()? recordUtterance,
  Future<void> Function(List<int> bytes, String mime)? playAudio,
  Future<bool> Function(bool enabled)? updateListenEnabled,
}) => VoiceRoomScreen(
  conversationId: 'group-capture',
  loadStatus: loadStatus,
  stream: stream,
  recordUtterance: recordUtterance,
  playAudio: playAudio,
  updateListenEnabled: updateListenEnabled,
);

Future<void> _openRoom(WidgetTester tester, CaptureModel model) async {
  final stream = _FakeStream();
  await _pushPage(
    tester,
    _roomPage(
      stream: stream,
      loadStatus: () async => _roomStatus(),
      recordUtterance: () async => _wav(),
      playAudio: (bytes, mime) async {},
      updateListenEnabled: (enabled) async => enabled,
    ),
  );
  await _tapKey(tester, 'voice-room-join');
  await _settle(tester);
  // 回到焦点：加入按钮在页面中部，滚动后截图会丢掉焦点区。
  await _ensureKey(tester, 'voice-room-focus');
}

Future<void> _openRoomSpeaking(WidgetTester tester, CaptureModel model) async {
  final stream = _FakeStream();
  final playback = Completer<void>();
  await _pushPage(
    tester,
    _roomPage(
      stream: stream,
      loadStatus: () async => _roomStatus(),
      recordUtterance: () async => _wav(),
      playAudio: (bytes, mime) => playback.future,
      updateListenEnabled: (enabled) async => enabled,
    ),
  );
  await _tapKey(tester, 'voice-room-join');
  stream.emit(
    VoiceRoomRelayedSpeech(
      fromAccountId: 'acct-linwu',
      seq: 4,
      mime: 'audio/wav',
      bytes: _wav(),
    ),
  );
  await _settle(tester);
  await _tapKey(tester, 'voice-room-play-0');
  await _settle(tester);
  await _ensureKey(tester, 'voice-room-focus');
}

Future<void> _openRoomEmpty(WidgetTester tester, CaptureModel model) async {
  final stream = _FakeStream();
  await _pushPage(
    tester,
    _roomPage(
      stream: stream,
      loadStatus: () async =>
          _roomStatus(participants: const <Map<String, Object?>>[]),
      recordUtterance: () async => _wav(),
      playAudio: (bytes, mime) async {},
      updateListenEnabled: (enabled) async => enabled,
    ),
  );
  await _settle(tester);
}

Future<void> _openRoomOffline(WidgetTester tester, CaptureModel model) async {
  await _pushPage(tester, _roomPage());
  await _settle(tester);
}

Future<void> _openRoomError(WidgetTester tester, CaptureModel model) async {
  final stream = _FakeStream();
  await _pushPage(
    tester,
    _roomPage(
      stream: stream,
      loadStatus: () async => throw const HostRequestException(
        Failure(FailureCode.forbidden, 'capture fixture'),
      ),
      recordUtterance: () async => _wav(),
      playAudio: (bytes, mime) async {},
      updateListenEnabled: (enabled) async => enabled,
    ),
  );
  await _settle(tester);
}

Future<void> _openVoiceEntry(WidgetTester tester, CaptureModel model) =>
    _pushPage(tester, VoiceWorkbenchLauncherScreen(model: model));

Future<void> _openVoiceProfile(WidgetTester tester, CaptureModel model) async {
  await _pushPage(
    tester,
    VoiceScreen(loadProfile: (aiId) async => _voiceProfile()),
  );
  await _enterKey(tester, 'voice-ai-id', 'ai_capture');
  await _tapKey(tester, 'voice-read');
  await _settle(tester);
  await _revealKey(tester, 'voice-profile');
}

Future<void> _openVoiceProfileMissing(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(
    tester,
    VoiceScreen(
      loadProfile: (aiId) async => throw const HostRequestException(
        Failure(FailureCode.notFound, 'capture fixture'),
      ),
    ),
  );
  await _enterKey(tester, 'voice-ai-id', 'ai_capture');
  await _tapKey(tester, 'voice-read');
  await _settle(tester);
}

Future<void> _openWorkbench(WidgetTester tester, CaptureModel model) async {
  await _pushPage(
    tester,
    VoiceWorkbenchScreen(
      aiId: 'ai_capture',
      api: _CaptureWorkbenchApi(),
      previewPlayback: (bytes, mime) async {},
    ),
  );
  await _settle(tester);
  await _auditWorkbench(tester);
}

/// 200% 字号布局审计：滚过懒构建的整页，确保下方分区也真正布局一次，
/// 溢出/异常会由 CAPTURE_EXCEPTION 行报告；结束后回到顶部截图。
Future<void> _auditWorkbench(WidgetTester tester) async {
  final scrollable = find.descendant(
    of: find.byKey(const Key('voice-wb-page')),
    matching: find.byType(Scrollable),
  );
  if (scrollable.evaluate().isEmpty) return;
  final position = tester.state<ScrollableState>(scrollable.first).position;
  var offset = 0.0;
  var guard = 0;
  while (offset < position.maxScrollExtent && guard < 40) {
    guard++;
    offset += 400;
    position.jumpTo(
      offset < position.maxScrollExtent ? offset : position.maxScrollExtent,
    );
    await tester.pump();
  }
  position.jumpTo(0);
  await tester.pump();
}

Future<void> _openWorkbenchPreview(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(
    tester,
    VoiceWorkbenchScreen(
      aiId: 'ai_capture',
      api: _CaptureWorkbenchApi(),
      previewPlayback: (bytes, mime) async {},
    ),
  );
  await _settle(tester);
  await _revealKey(tester, 'voice-wb-preview-section');
  // 分区标题留在视口顶部；直接点按钮，不再二次滚动。
  await _tapShownKey(tester, 'voice-wb-preview-current');
  await _settle(tester);
}

Future<void> _openWorkbenchLoading(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(
    tester,
    VoiceWorkbenchScreen(aiId: 'ai_capture', api: _LoadingWorkbenchApi()),
  );
  await _settle(tester);
}

Future<void> _openWorkbenchFailed(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(
    tester,
    VoiceWorkbenchScreen(
      aiId: 'ai_capture',
      api: _CaptureWorkbenchApi(failRead: true),
    ),
  );
  await _settle(tester);
}

Future<void> _openWorkbenchUnwired(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(tester, const VoiceWorkbenchScreen(aiId: 'ai_capture'));
  await _settle(tester);
}

/// Brings a lazily built target into view: scrolls the workbench list until the
/// key exists, then makes it visible. Used only by the workbench preview scene.
Future<void> _revealKey(WidgetTester tester, String key) async {
  final target = find.byKey(Key(key));
  if (target.evaluate().isEmpty) {
    final scrollable = find.descendant(
      of: find.byKey(const Key('voice-wb-page')),
      matching: find.byType(Scrollable),
    );
    if (scrollable.evaluate().isEmpty) {
      debugPrint('CAPTURE_WARN no workbench scrollable for $key');
      return;
    }
    try {
      await tester.scrollUntilVisible(
        target,
        300,
        scrollable: scrollable.first,
      );
    } catch (error) {
      debugPrint('CAPTURE_WARN cannot scroll to $key: ${_firstLine(error)}');
      return;
    }
  }
  if (target.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(target.first);
  await tester.pump();
}

/// 直接让已构建的目标可见（如页面顶部焦点），不假设懒构建。
Future<void> _ensureKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
}

/// 点击当前已经可见的目标，不再调整滚动位置（用于保留分区标题）。
Future<void> _tapShownKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.tap(finder.first, warnIfMissed: false);
  await tester.pump();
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

Future<void> _enterKey(WidgetTester tester, String key, String text) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.enterText(finder.first, text);
  await tester.pump();
}

void main() {
  final env = Platform.environment;
  final out = (env['CAPTURE_OUT'] ?? '').trim();
  if (out.isEmpty) {
    test('capture is off (set CAPTURE_OUT)', () {}, skip: true);
    return;
  }
  final unknown = <String>[];
  final names = _pick(env['CAPTURE_SCENARIO'], [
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
    await _render(tester, scenario, mode);
    final added = await _alias(_usedFamilies(tester));
    if (added.isNotEmpty) {
      debugPrint('CAPTURE_FONTS +${added.join(', ')} (rendering $file again)');
      errors.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await _render(tester, scenario, mode);
    }
    await _writePng(tester, '$out${Platform.pathSeparator}$file', file);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    FlutterError.onError = onError;
    debugDisableShadows = shadows;
    WidgetsApp.debugAllowBannerOverride = banner;
    tester.view.reset();
  }
  for (final error in errors) {
    debugPrint('CAPTURE_EXCEPTION $file: $error');
  }
}

Future<void> _render(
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
