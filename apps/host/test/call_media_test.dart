// 阶段七：1v1 通话实时管线测试（真实 SQLite + Fake 适配器/WS/大脑）。
//
// 覆盖 CONTRACT-v1 §3.1/§3.2：归属/防探测、ringing→answer→active、30s 未接、
// 一轮 ASR→LLM→TTS 的下行顺序与上限、TTS/ASR/大脑降级、打断丢弃+截断标记、
// 视觉正常/未配置/坏帧（仅临时上下文）、摘要卡 kind/body 与 clientMsgId 幂等、
// 原始音视频不落盘。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/composition/media_ports.dart';
import 'package:jingyu_host/src/composition/usage_recording.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/call_media.dart';
import 'package:jingyu_host/src/voice/calls.dart';
import 'package:jingyu_host/src/voice/sqlite_calls.dart';
import 'package:jingyu_host/src/voice/sqlite_voice_profiles.dart';
import 'package:jingyu_host/src/voice/vision_understanding.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_migrations.dart';
import 'package:jingyu_host/src/voice/voice_stream.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  aiIdentityMigration,
  privateConversationMigration,
  ...voiceMigrations,
];

/// Extra migrations for T4 metered call tests: provider registry, binding
/// matrix and the new usage ledger.
const _meteredMigrations = <Migration>[
  ..._migrations,
  ...modelsMigrations,
  ...usageMigrations,
  budgetTimezoneMigration,
  usageAccountingMigration,
  bindingMigration,
];

const _owner = 'owner';
const _other = 'other';
const _ai = 'profile';
const _aiAccount = 'ai';
const _dm = 'dm-ai-owner';

final _aiId = AiId.parse(_ai);

/// 可注入反应/音频/闸门的 TTS 假适配器。
class _TestTts implements TtsAdapter {
  _TestTts({
    this.available = true,
    this.audio,
    this.mimeType = 'audio/mpeg',
    this.durationMs = 1200,
    this.gate,
  });

  bool available;
  Uint8List? audio;
  String mimeType;
  int durationMs;
  Completer<void>? gate;

  int calls = 0;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  @override
  String get vendorKey => 'SECRET-VENDOR-KEY';

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async {
    calls++;
    requests.add(<String, Object?>{
      'provider': provider,
      'model': model,
      'voiceId': voiceId,
      'text': text,
      'params': params,
    });
    final pending = gate;
    if (pending != null) await pending.future;
    if (!available) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, 'TTS 不可用');
    }
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'audio-$calls',
        duration: Duration(milliseconds: durationMs),
        audio: audio,
        mimeType: mimeType,
      ),
    );
  }
}

/// 可注入失败/闸门的文本大脑。
class _TestBrain implements CallBrain {
  _TestBrain({
    this.replyText = '我在听，你继续说。',
    this.fail = false,
    this.gate,
  });

  String replyText;
  bool fail;
  Completer<void>? gate;

  int calls = 0;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  @override
  Future<Result<String>> reply({
    required String ownerAccountId,
    required AiId ai,
    required String conversationId,
    required String userText,
    String? visionSummary,
    required String requestId,
  }) async {
    calls++;
    requests.add(<String, Object?>{
      'ownerAccountId': ownerAccountId,
      'ai': ai.value,
      'conversationId': conversationId,
      'userText': userText,
      'visionSummary': visionSummary,
      'requestId': requestId,
    });
    final pending = gate;
    if (pending != null) await pending.future;
    if (fail) {
      return err<String>(FailureCode.modelUnavailable, '大脑不可用');
    }
    return Ok<String>(replyText);
  }
}

/// 可视理解 Fake：只记录收到的是客户端已脱敏帧。
class _TestVision implements VisionUnderstanding {
  _TestVision({
    this.summary = '画面里有一杯咖啡和一台笔记本电脑。',
    this.fail = false,
  });

  String summary;
  bool fail;
  int calls = 0;
  final List<int> frameSizes = <int>[];

  @override
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  }) async {
    calls++;
    frameSizes.add(imageBytes.length);
    if (fail) {
      return err<VisionDescription>(
        FailureCode.modelUnavailable,
        '视觉模型不可用',
      );
    }
    return Ok<VisionDescription>(VisionDescription(summary: summary));
  }
}

/// 记录收到的是客户端已脱敏帧的上下文假实现（模型接入绑定路径）。
class _ContextualTestVision implements ContextualVisionUnderstanding {
  _ContextualTestVision({this.summary = '上下文画面描述。'});

  String summary;
  int calls = 0;
  AccountId? owner;
  AiId? ai;

  @override
  Future<Result<VisionDescription>> describe({
    required List<int> imageBytes,
    required String mime,
  }) async =>
      err<VisionDescription>(FailureCode.modelUnavailable, '视觉理解缺少调用上下文');

  @override
  Future<Result<VisionDescription>> describeFor({
    required AccountId ownerAccountId,
    required AiId ai,
    required List<int> imageBytes,
    required String mime,
  }) async {
    calls++;
    owner = ownerAccountId;
    this.ai = ai;
    return Ok<VisionDescription>(VisionDescription(summary: summary));
  }
}

/// 记录下行帧的假 WebSocket。
class _FakeVoiceSocket implements VoiceSocket {
  final StreamController<Object?> _controller =
      StreamController<Object?>();

  final List<String> sentText = <String>[];
  final List<List<int>> sentBytes = <List<int>>[];
  int? closeCode;
  String closeReason = '';
  bool peerEnded = false;

  @override
  Stream<Object?> get frames => _controller.stream;

  @override
  Future<void> sendText(String text) async {
    sentText.add(text);
  }

  @override
  Future<void> sendBytes(List<int> bytes) async {
    sentBytes.add(List<int>.of(bytes));
  }

  @override
  Future<void> close([int code = 1000, String reason = '']) async {
    if (_controller.isClosed) return;
    closeCode = code;
    closeReason = reason;
    // 不 await close：宿主可能正在消费该流（close 的 Future 要等消费方
    // 处理完 done 才完成），await 会自锁死。真实 WebSocket 的 close 也是
    // 请求式关闭，不阻塞在接收循环里。
    unawaited(_controller.close());
  }

  void receive(Object? frame) {
    if (!_controller.isClosed) _controller.add(frame);
  }

  Future<void> endPeer() async {
    peerEnded = true;
    if (!_controller.isClosed) unawaited(_controller.close());
  }
}

class _Session {
  _Session(this.socket, this.done);

  final _FakeVoiceSocket socket;
  final Future<void> done;
}

typedef _CallGatewayBuilder =
    Future<VoiceGateway> Function(
      SqliteVoiceProfiles profiles,
      FakeClock clock,
      SqliteDatabase db,
      AesGcmColumnCipher cipher,
      _TestTts tts,
      FakeAsrAdapter asr,
    );

class _Fixture {
  _Fixture._({
    required this.directory,
    required this.db,
    required this.clock,
    required this.cipher,
    required this.profiles,
    required this.calls,
    required this.messages,
    required this.tts,
    required this.asr,
    required this.gateway,
    required this.brain,
    required this.service,
    required this.vision,
  });

  final Directory directory;
  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;
  final SqliteVoiceProfiles profiles;
  final SqliteCallService calls;
  final SqliteMessageStore messages;
  final _TestTts tts;
  final FakeAsrAdapter asr;
  final VoiceGateway gateway;
  final _TestBrain brain;
  final CallMediaService service;
  final VisionUnderstanding? vision;

  static Future<_Fixture> create({
    bool ttsAvailable = true,
    _TestTts? tts,
    _TestBrain? brain,
    VisionUnderstanding? vision,
    String asrText = '你好呀',
    bool asrAvailable = true,
    List<Migration>? migrations,
    _CallGatewayBuilder? gatewayBuilder,
  }) async {
    final directory = await Directory.systemTemp.createTemp('call-media-');
    final db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: migrations ?? _migrations,
    );
    final clock = FakeClock(DateTime.utc(2026, 1, 1));
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    await db.execute(
      "INSERT INTO account VALUES ('owner','Owner','human',0,0,'h',0,0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('other','Other','human',0,0,'h2',0,0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('ai','AI','ai',0,0,NULL,0,0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile','ai')");
    await db.execute("INSERT INTO direct_conversations VALUES ('$_dm','ai','owner',0)");
    final profiles = SqliteVoiceProfiles(database: db, clock: clock);
    final created = await profiles.create(
      ai: _aiId,
      provider: 'minimax',
      model: 'speech-01',
      voiceId: 'v-100',
      consentRef: 'consent-1',
      grantedBy: 'owner',
      params: const <String, Object?>{'speed': 1.0},
    );
    if (created.isErr) {
      throw StateError('voice profile fixture failed: ${created.failureOrNull}');
    }
    final calls = SqliteCallService(database: db, clock: clock);
    final messages = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final ttsAdapter =
        tts ?? _TestTts(available: ttsAvailable, audio: _mp3Bytes);
    final asrAdapter = FakeAsrAdapter(available: asrAvailable, text: asrText);
    final gateway = gatewayBuilder != null
        ? await gatewayBuilder(
            profiles,
            clock,
            db,
            cipher,
            ttsAdapter,
            asrAdapter,
          )
        : VoiceGateway(
            profiles: profiles,
            tts: ttsAdapter,
            asr: asrAdapter,
            clock: clock,
          );
    final brainAdapter = brain ?? _TestBrain();
    final service = CallMediaService(
      database: db,
      clock: clock,
      voice: gateway,
      profiles: profiles,
      calls: calls,
      messages: messages,
      cipher: cipher,
      brain: brainAdapter,
      vision: vision,
    );
    return _Fixture._(
      directory: directory,
      db: db,
      clock: clock,
      cipher: cipher,
      profiles: profiles,
      calls: calls,
      messages: messages,
      tts: ttsAdapter,
      asr: asrAdapter,
      gateway: gateway,
      brain: brainAdapter,
      service: service,
      vision: vision,
    );
  }

  Future<void> close() async {
    await db.close();
    await directory.delete(recursive: true);
  }

  /// 让事件循环推进若干毫秒（真实 SQLite/异步帧处理）。
  Future<void> pump() async {
    for (var i = 0; i < 12; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> idle(String callId) async {
    await pump();
    await service.whenIdle(callId);
    await pump();
  }

  Future<void> waitFor(bool Function() predicate, String reason) async {
    for (var i = 0; i < 300; i++) {
      if (predicate()) return;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    fail('等待超时：$reason');
  }

  _Session openSession(String callId, {String account = _owner}) {
    final socket = _FakeVoiceSocket();
    final done = service.handleSession(
      socket: socket,
      principal: Principal(accountId: account, deviceId: 'device-1'),
      pathParams: <String, String>{'callId': callId},
    );
    return _Session(socket, done);
  }
}

final Uint8List _mp3Bytes = Uint8List.fromList(const <int>[
  0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // ID3
  0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05,
]);

Uint8List _wav({int samples = 1600, int sampleRate = 16000, int channels = 1}) {
  final dataBytes = samples * 2 * channels;
  final bytes = Uint8List(44 + dataBytes);
  final view = ByteData.sublistView(bytes);
  bytes.setAll(0, 'RIFF'.codeUnits);
  view.setUint32(4, 36 + dataBytes, Endian.little);
  bytes.setAll(8, 'WAVE'.codeUnits);
  bytes.setAll(12, 'fmt '.codeUnits);
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, channels, Endian.little);
  view.setUint32(24, sampleRate, Endian.little);
  view.setUint32(28, sampleRate * 2 * channels, Endian.little);
  view.setUint16(32, 2 * channels, Endian.little);
  view.setUint16(34, 16, Endian.little);
  bytes.setAll(36, 'data'.codeUnits);
  view.setUint32(40, dataBytes, Endian.little);
  for (var i = 0; i < dataBytes; i++) {
    bytes[44 + i] = (i * 37 + 11) & 0xff;
  }
  return bytes;
}

Uint8List _png({int width = 512, int height = 320}) {
  final bytes = Uint8List(1024);
  bytes.setAll(0, const <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  ]);
  final view = ByteData.sublistView(bytes);
  view.setUint32(8, 13, Endian.big);
  bytes.setAll(12, 'IHDR'.codeUnits);
  view.setUint32(16, width, Endian.big);
  view.setUint32(20, height, Endian.big);
  bytes[24] = 8;
  bytes[25] = 6;
  for (var i = 28; i < bytes.length; i++) {
    bytes[i] = (i * 31 + 7) & 0xff;
  }
  return bytes;
}

List<Map<String, Object?>> _frames(_FakeVoiceSocket socket) => <Map<String, Object?>>[
  for (final text in socket.sentText)
    (jsonDecode(text) as Map<String, dynamic>).cast<String, Object?>(),
];

List<String> _types(_FakeVoiceSocket socket) => <String>[
  for (final frame in _frames(socket)) frame['type']! as String,
];

Map<String, Object?> _payload(_FakeVoiceSocket socket, String type) {
  final frame = _frames(socket).firstWhere(
    (candidate) => candidate['type'] == type,
    orElse: () => throw StateError('no $type frame; got ${_types(socket)}'),
  );
  return (frame['payload']! as Map).cast<String, Object?>();
}

List<Map<String, Object?>> _payloads(_FakeVoiceSocket socket, String type) =>
    <Map<String, Object?>>[
      for (final frame in _frames(socket))
        if (frame['type'] == type)
          (frame['payload']! as Map).cast<String, Object?>(),
    ];

void _send(
  _FakeVoiceSocket socket,
  String type,
  Map<String, Object?> payload,
) {
  socket.receive(encodeVoiceControlFrame(type: type, payload: payload));
}

void _sendUtterance(
  _FakeVoiceSocket socket,
  Uint8List wav, {
  bool fragment = false,
}) {
  _send(socket, VoiceClientFrameType.callUtterance, <String, Object?>{
    'mime': 'audio/wav',
    'size': wav.length,
  });
  if (!fragment) {
    socket.receive(wav);
    return;
  }
  final half = wav.length ~/ 2;
  socket.receive(wav.sublist(0, half));
  socket.receive(wav.sublist(half));
}

void _sendVision(
  _FakeVoiceSocket socket,
  Uint8List image, {
  String mime = 'image/png',
  int? longEdge,
}) {
  _send(socket, VoiceClientFrameType.callVision, <String, Object?>{
    'mime': mime,
    'size': image.length,
    'longEdge': ?longEdge,
  });
  socket.receive(image);
}

Future<void> _startCall(_Fixture f, String callId) async {
  final started = await f.calls.start(
    callId: callId,
    ai: _aiId,
    peerAccountId: _owner,
  );
  expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
}

Future<_Session> _answerCall(_Fixture f, String callId) async {
  await _startCall(f, callId);
  final session = f.openSession(callId);
  await f.waitFor(
    () => _types(session.socket).contains(VoiceHostFrameType.ready),
    'ready frame',
  );
  _send(session.socket, VoiceClientFrameType.callAnswer, const {});
  await f.waitFor(
    () => _types(session.socket).contains(VoiceHostFrameType.state),
    'active state',
  );
  expect(_payload(session.socket, VoiceHostFrameType.state)['state'], 'active');
  return session;
}

void main() {
  late _Fixture f;

  tearDown(() async {
    await f.close();
  });

  group('authorize', () {
    test('owner true; foreign owner / missing / malformed false', () async {
      await _startCall(f = await _createFixture(), 'c1');
      final service = f.service;
      const owner = Principal(accountId: _owner, deviceId: 'd');
      const other = Principal(accountId: _other, deviceId: 'd');
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const <String, String>{'callId': 'c1'},
        ),
        isTrue,
      );
      expect(
        await service.authorize(
          principal: other,
          pathParams: const <String, String>{'callId': 'c1'},
        ),
        isFalse,
      );
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const <String, String>{'callId': 'missing'},
        ),
        isFalse,
      );
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const <String, String>{'callId': 'bad id'},
        ),
        isFalse,
      );
      // 归属撤销后统一 false，避免探测。
      await f.db.execute(
        "UPDATE ai_operator SET operator_id='other' WHERE ai_id='ai'",
      );
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const <String, String>{'callId': 'c1'},
        ),
        isFalse,
      );
    });

    test('disabled owner account is false', () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      await f.db.execute("UPDATE account SET disabled=1 WHERE id='owner'");
      expect(
        await f.service.authorize(
          principal: const Principal(accountId: _owner, deviceId: 'd'),
          pathParams: const <String, String>{'callId': 'c1'},
        ),
        isFalse,
      );
    });
  });

  group('ringing → answer → active', () {
    test('ready carries state/voice revision, answer flips to active', () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      final session = f.openSession('c1');
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.ready),
        'ready',
      );
      final ready = _payload(session.socket, VoiceHostFrameType.ready);
      expect(ready['callId'], 'c1');
      expect(ready['aiId'], _ai);
      expect(ready['state'], 'ringing');
      final voice = (ready['voice']! as Map).cast<String, Object?>();
      expect(voice['provider'], 'minimax');
      expect(voice['revision'], 1);

      _send(session.socket, VoiceClientFrameType.callAnswer, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.state),
        'state',
      );
      expect(_payload(session.socket, VoiceHostFrameType.state)['state'], 'active');
      expect((await f.calls.get(callId: 'c1')).value.state, CallState.active);
      await session.socket.endPeer();
      await session.done;
    });

    test('answer after 30s ring timeout is conflict + close 1008', () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      f.clock.advance(const Duration(seconds: 30));
      final session = f.openSession('c1');
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.ready),
        'ready',
      );
      _send(session.socket, VoiceClientFrameType.callAnswer, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.error),
        'error',
      );
      expect(
        _payload(session.socket, VoiceHostFrameType.error)['code'],
        'conflict',
      );
      await f.waitFor(() => session.socket.closeCode == 1008, 'close 1008');
      expect((await f.calls.get(callId: 'c1')).value.state, CallState.missed);
      await session.done;
    });

    test('utterance while ringing is conflict and does not kill the call',
        () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      final session = f.openSession('c1');
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.ready),
        'ready',
      );
      _sendUtterance(session.socket, _wav());
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.error),
        'conflict error',
      );
      expect(
        _payload(session.socket, VoiceHostFrameType.error)['code'],
        'conflict',
      );
      expect(session.socket.closeCode, isNull);
      _send(session.socket, VoiceClientFrameType.callAnswer, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.state),
        'active',
      );
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(_types(session.socket), contains(VoiceHostFrameType.speech));
      await session.socket.endPeer();
      await session.done;
    });
  });

  group('one turn: ASR → brain → TTS', () {
    test('fragmented WAV → transcript → speech frame then mp3 bytes',
        () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      final wav = _wav();
      _sendUtterance(session.socket, wav, fragment: true);
      await f.idle('c1');
      expect(f.asr.calls, 1);
      expect(f.brain.calls, 1);
      expect(f.tts.calls, 1);

      final types = _types(session.socket);
      final userIndex = types.indexOf(VoiceHostFrameType.transcript);
      final speechIndex = types.lastIndexOf(VoiceHostFrameType.speech);
      expect(userIndex, greaterThanOrEqualTo(0));
      expect(speechIndex, greaterThan(userIndex));
      // 正常路径：用户字幕 + speech（speech.text 即 AI 字幕，客户端本地渲染）。
      final transcripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      );
      expect(transcripts, hasLength(1));
      expect(transcripts.single['role'], 'user');
      expect(transcripts.single['text'], '你好呀');
      expect(transcripts.single['final'], true);
      expect(types.indexOf(VoiceHostFrameType.speech), types.length - 1);
      expect(types, isNot(contains(VoiceHostFrameType.error)));

      final speech = _payload(session.socket, VoiceHostFrameType.speech);
      expect(speech['mime'], 'audio/mpeg');
      expect(speech['durationMs'], 1200);
      expect(speech['text'], '我在听，你继续说。');
      final mouth = (speech['mouth']! as List).cast<num>();
      expect(mouth.length, inInclusiveRange(2, 4));
      for (final value in mouth) {
        expect(value, inInclusiveRange(0, 1));
      }
      expect(session.socket.sentBytes, hasLength(1));
      expect(session.socket.sentBytes.single, _mp3Bytes);
      // 音色不变：适配器收到固定 voice_id。
      expect(f.tts.requests.single['voiceId'], 'v-100');
      expect(f.tts.requests.single['provider'], 'minimax');
      expect(f.brain.requests.single['conversationId'], _dm);
      expect(f.brain.requests.single['visionSummary'], isNull);
      await session.socket.endPeer();
      await session.done;
    });

    test('speech payload reflects vendor mime/duration and bounded mouth',
        () async {
      final tts = _TestTts(
        audio: _mp3Bytes,
        mimeType: 'audio/wav',
        durationMs: 777,
      );
      f = await _createFixture(tts: tts);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final speech = _payload(session.socket, VoiceHostFrameType.speech);
      expect(speech['mime'], 'audio/wav');
      expect(speech['durationMs'], 777);
      for (final value in (speech['mouth']! as List).cast<num>()) {
        expect(value, inInclusiveRange(0, 1));
      }
      await session.socket.endPeer();
      await session.done;
    });

    test('oversized TTS audio is bounded: transcript only, no speech bytes',
        () async {
      final oversized = Uint8List(maxVoiceUtteranceBytes + 1)
        ..setAll(0, _mp3Bytes);
      final tts = _TestTts(audio: oversized);
      f = await _createFixture(tts: tts);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(tts.calls, 1);
      expect(_types(session.socket), isNot(contains(VoiceHostFrameType.speech)));
      expect(session.socket.sentBytes, isEmpty);
      final transcripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      );
      expect(transcripts.last['role'], 'ai');
      expect(transcripts.last['text'], '我在听，你继续说。');
      await session.socket.endPeer();
      await session.done;
    });

    test('TTS failure downgrades to text only and keeps voice_id', () async {
      f = await _createFixture(ttsAvailable: false);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final types = _types(session.socket);
      expect(types, isNot(contains(VoiceHostFrameType.speech)));
      expect(session.socket.sentBytes, isEmpty);
      final transcripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      );
      expect(transcripts.last['role'], 'ai');
      expect(transcripts.last['text'], '我在听，你继续说。');
      expect(f.tts.requests.single['voiceId'], 'v-100');
      final profile = await f.profiles.get(ai: _aiId);
      expect(profile.value.voiceId, 'v-100');
      await session.socket.endPeer();
      await session.done;
    });

    test('ASR failure sends an honest notice and keeps the call alive',
        () async {
      f = await _createFixture(asrAvailable: false);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final transcripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      );
      expect(transcripts.single['role'], 'user');
      expect(transcripts.single['text'], callAsrUnavailableNotice);
      expect(f.brain.calls, 0);
      expect(f.tts.calls, 0);
      // 会话未关闭，仍可继续。
      expect(session.socket.closeCode, isNull);
      await session.socket.endPeer();
      await session.done;
    });

    test('brain failure reports modelUnavailable without fake audio', () async {
      f = await _createFixture(brain: _TestBrain(fail: true));
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final errors = _payloads(session.socket, VoiceHostFrameType.error);
      expect(errors.single['code'], 'modelUnavailable');
      expect(_types(session.socket), isNot(contains(VoiceHostFrameType.speech)));
      expect(session.socket.sentBytes, isEmpty);
      await session.socket.endPeer();
      await session.done;
    });

    test('malformed WAV is rejected but the session continues', () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      final junk = Uint8List.fromList(List<int>.generate(100, (i) => i));
      _send(session.socket, VoiceClientFrameType.callUtterance, <String, Object?>{
        'mime': 'audio/wav',
        'size': junk.length,
      });
      session.socket.receive(junk);
      await f.idle('c1');
      expect(
        _payloads(session.socket, VoiceHostFrameType.error).single['code'],
        'invalidArgument',
      );
      expect(f.asr.calls, 0);
      // 会话未关闭：再来一句正常语音。
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(_types(session.socket), contains(VoiceHostFrameType.speech));
      await session.socket.endPeer();
      await session.done;
    });

    test('unexpected binary / bad JSON / room frame close 1008', () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      final session = f.openSession('c1');
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.ready),
        'ready',
      );
      session.socket.receive(<int>[1, 2, 3]);
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.error),
        'unexpected binary error',
      );
      await f.waitFor(() => session.socket.closeCode == 1008, 'close 1008');
      await session.done;

      // 坏 JSON：独立通话，避免上一会话收尾影响状态。
      await _startCall(f, 'c2');
      final session2 = f.openSession('c2');
      await f.waitFor(
        () => _types(session2.socket).contains(VoiceHostFrameType.ready),
        'ready 2',
      );
      session2.socket.receive('not-json');
      await f.waitFor(
        () => _types(session2.socket).contains(VoiceHostFrameType.error),
        'bad json error',
      );
      await f.waitFor(() => session2.socket.closeCode == 1008, 'close 1008');
      await session2.done;

      // 1v1 通话会话不接受 room.* 帧。
      await _startCall(f, 'c3');
      final session3 = f.openSession('c3');
      await f.waitFor(
        () => _types(session3.socket).contains(VoiceHostFrameType.ready),
        'ready 3',
      );
      _send(session3.socket, VoiceClientFrameType.roomJoin, const {});
      await f.waitFor(
        () => _types(session3.socket).contains(VoiceHostFrameType.error),
        'room join error',
      );
      await f.waitFor(() => session3.socket.closeCode == 1008, 'close 1008');
      await session3.done;
    });

    test('ping receives pong', () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      _send(session.socket, VoiceClientFrameType.ping, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.pong),
        'pong',
      );
      await session.socket.endPeer();
      await session.done;
    });
  });

  group('T4 call metering', () {
    test('ASR/TTS settle under call task ids; denial degrades to text', () async {
      final httpPaths = <String>[];
      Future<Result<GuardedResponse>> http(
        String method,
        Uri uri, {
        Map<String, String> headers = const <String, String>{},
        List<int>? body,
      }) async {
        httpPaths.add(uri.path);
        if (uri.path.endsWith('/audio/speech')) {
          return Ok<GuardedResponse>(
            GuardedResponse(
              statusCode: 200,
              headers: const <String, List<String>>{
                'content-type': <String>['audio/mpeg'],
              },
              body: _mp3Bytes,
            ),
          );
        }
        if (uri.path.endsWith('/audio/transcriptions')) {
          return Ok<GuardedResponse>(
            GuardedResponse(
              statusCode: 200,
              headers: const <String, List<String>>{
                'content-type': <String>['application/json'],
              },
              body: utf8.encode(jsonEncode(<String, Object?>{'text': '你好呀'})),
            ),
          );
        }
        return Ok<GuardedResponse>(
          GuardedResponse(
            statusCode: 404,
            headers: const <String, List<String>>{},
            body: utf8.encode('{}'),
          ),
        );
      }

      Future<Result<void>> configure(
        SqliteDatabase db,
        FakeClock clock, {
        required int mediaLimit,
      }) => BudgetConfiguration.forOwner(
        ownerId: _owner,
        db: db,
        clock: clock,
      ).configure(
        _aiId,
        UsageBudget(
          dailyTokens: 10000,
          layerLimits: <BudgetLayer, int>{
            for (final layer in BudgetLayer.values)
              layer: layer == BudgetLayer.b2DeepChat ? 5000 : 0,
          },
          capabilityLimits: <ProviderCapability, int>{
            for (final capability in ProviderCapability.values)
              capability:
                  capability == ProviderCapability.tts ||
                      capability == ProviderCapability.asr
                  ? mediaLimit
                  : 0,
          },
        ),
        offsetMinutes: 0,
      );

      f = await _createFixture(
        migrations: _meteredMigrations,
        gatewayBuilder: (profiles, clock, db, cipher, tts, asr) async {
          final guard = UrlGuard(
            resolver: (_) async =>
                <InternetAddress>[InternetAddress('8.8.8.8')],
          );
          final providers = ProviderRegistry.forOwner(
            ownerId: _owner,
            db: db,
            cipher: cipher,
            urlGuard: guard,
            clock: clock,
          );
          final providerId = (await providers.create(
            name: 'media',
            baseUrl: 'https://media.example/v1',
            apiKey: 'media-secret',
            capabilities: <ProviderCapability>{
              ProviderCapability.tts,
              ProviderCapability.asr,
            },
          )).value.id;
          final bindings = BindingMatrix.forOwner(_owner, db);
          for (final (capability, model) in <(ProviderCapability, String)>[
            (ProviderCapability.tts, 'tts-model'),
            (ProviderCapability.asr, 'asr-model'),
          ]) {
            final bound = await bindings.set(
              _aiId,
              capability,
              providerId: providerId,
              model: model,
            );
            expect(bound.isOk, isTrue, reason: '${bound.failureOrNull}');
          }
          final configured = await configure(db, clock, mediaLimit: 100);
          expect(
            configured.isOk,
            isTrue,
            reason: '${configured.failureOrNull}',
          );
          return VoiceGateway(
            profiles: profiles,
            tts: tts,
            asr: asr,
            clock: clock,
            usageRecorderFor: ({required ownerId, required ai}) =>
                usageRecorderFor(
                  db: db,
                  clock: clock,
                  ownerId: ownerId,
                  ai: ai,
                ),
            ttsBindingResolver: ttsBindingResolverFor(
              database: db,
              cipher: cipher,
              urlGuard: guard,
              clock: clock,
              request: http,
            ),
            asrBindingResolver: asrBindingResolverFor(
              database: db,
              cipher: cipher,
              urlGuard: guard,
              clock: clock,
              request: http,
            ),
          );
        },
      );
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');

      expect(_types(session.socket), contains(VoiceHostFrameType.speech));
      final callHash = sha256
          .convert(utf8.encode('c1'))
          .toString()
          .substring(0, 16);
      final task1 = 'call_${callHash}_1';
      final attempts = await f.db.query(
        'SELECT * FROM usage_attempts ORDER BY request_id',
      );
      expect(attempts.map((row) => row['request_id']), <String>[
        '${task1}_asr',
        '${task1}_tts',
      ]);
      expect(attempts.every((row) => row['task_id'] == task1), isTrue);
      expect(attempts.map((row) => row['capability']), <String>['asr', 'tts']);
      expect(attempts.every((row) => row['origin'] == 'call'), isTrue);
      expect(attempts.every((row) => row['state'] == 'settled'), isTrue);

      final asrItems = await f.db.query(
        "SELECT i.item_key,i.actual FROM usage_items i JOIN usage_attempts a ON a.attempt_pk=i.attempt_pk WHERE a.request_id=?",
        ['${task1}_asr'],
      );
      expect(asrItems.single['item_key'], 'audio_ms');
      expect(asrItems.single['actual'], '100');
      final ttsItems = await f.db.query(
        "SELECT i.item_key,i.actual FROM usage_items i JOIN usage_attempts a ON a.attempt_pk=i.attempt_pk WHERE a.request_id=?",
        ['${task1}_tts'],
      );
      expect(ttsItems.single['item_key'], 'tts_characters');
      expect(ttsItems.single['actual'], '9');

      // Deny both media capabilities for the second turn: ASR degrades to the
      // honest notice, the brain/TTS are never called, no fake audio is sent.
      final denied = await configure(f.db, f.clock, mediaLimit: 0);
      expect(denied.isOk, isTrue, reason: '${denied.failureOrNull}');
      final speechFramesBefore = _payloads(
        session.socket,
        VoiceHostFrameType.speech,
      ).length;
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final task2 = 'call_${callHash}_2';
      final deniedRows = await f.db.query(
        'SELECT * FROM usage_attempts WHERE request_id=?',
        ['${task2}_asr'],
      );
      expect(deniedRows, hasLength(1));
      expect(deniedRows.single['state'], 'noCharge');
      expect(deniedRows.single['reason'], 'limitExceeded');
      expect(
        await f.db.query('SELECT * FROM usage_attempts WHERE request_id=?', [
          '${task2}_tts',
        ]),
        isEmpty,
      );
      final transcripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      );
      expect(
        transcripts.where((t) => t['text'] == callAsrUnavailableNotice),
        hasLength(1),
      );
      expect(
        _payloads(session.socket, VoiceHostFrameType.speech).length,
        speechFramesBefore,
      );
      expect(f.brain.calls, 1);
      expect(httpPaths.where((p) => p.endsWith('/audio/speech')), hasLength(1));
      await session.socket.endPeer();
      await session.done;
    });
  });

  group('interrupt', () {
    test('in-flight brain result is discarded and marked truncated', () async {
      final gate = Completer<void>();
      final brain = _TestBrain(replyText: '这句话还没说完', gate: gate);
      f = await _createFixture(brain: brain);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.waitFor(() => brain.calls == 1, 'brain called');
      _send(session.socket, VoiceClientFrameType.callInterrupt, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.interrupted),
        'interrupted',
      );
      final interrupted = _payload(
        session.socket,
        VoiceHostFrameType.interrupted,
      );
      expect(interrupted['marker'], '中途被打断');
      expect(interrupted['seq'], isA<int>());
      // 结果晚到：必须被丢弃，不产生 AI 语音/字幕。
      gate.complete();
      await f.idle('c1');
      expect(f.tts.calls, 0);
      expect(_types(session.socket), isNot(contains(VoiceHostFrameType.speech)));
      final aiTranscripts = _payloads(
        session.socket,
        VoiceHostFrameType.transcript,
      ).where((payload) => payload['role'] == 'ai').toList();
      expect(aiTranscripts, isEmpty);
      final truncated = f.service.truncatedUtterancesOf('c1');
      expect(truncated, hasLength(1));
      expect(truncated.single.text, '这句话还没说完');
      expect(truncated.single.interrupted, isTrue);
      expect(truncated.single.marker, '中途被打断');
      await session.socket.endPeer();
      await session.done;
    });

    test('in-flight TTS interrupts: authoritative outcome truncated + clean',
        () async {
      final gate = Completer<void>();
      final tts = _TestTts(audio: _mp3Bytes, gate: gate);
      f = await _createFixture(tts: tts);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.waitFor(() => tts.calls == 1, 'tts called');
      _send(session.socket, VoiceClientFrameType.callInterrupt, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.interrupted),
        'interrupted',
      );
      final outcome = f.service.lastInterruptionOutcomeOf('c1');
      expect(outcome, isNotNull);
      expect(outcome!.truncated, isTrue);
      expect(outcome.marker, '中途被打断');
      expect(outcome.llmCancelled, isTrue);
      expect(outcome.ttsQueueEmpty, isTrue);
      expect(outcome.playbackStopped, isTrue);
      // 既有 CallService 运行时也记录了被截断句。
      expect(f.calls.utterancesOf('c1'), isNotEmpty);
      expect(f.calls.utterancesOf('c1').last.marker, '中途被打断');
      // 晚到的 TTS 音频不再发送。
      gate.complete();
      await f.idle('c1');
      expect(_types(session.socket), isNot(contains(VoiceHostFrameType.speech)));
      expect(session.socket.sentBytes, isEmpty);
      expect(f.service.truncatedUtterancesOf('c1'), isNotEmpty);
      await session.socket.endPeer();
      await session.done;
    });
  });

  group('vision', () {
    test('accepted frame → visual_unverified summary used as ephemeral context',
        () async {
      final vision = _TestVision(summary: '画面里有一杯咖啡和一台笔记本电脑。');
      f = await _createFixture(vision: vision);
      final session = await _answerCall(f, 'c1');
      final before = await f.messages.headSeq(_dm);
      _sendVision(session.socket, _png());
      await f.idle('c1');
      expect(vision.calls, 1);
      final visionFrame = _payload(session.socket, VoiceHostFrameType.vision);
      expect(visionFrame['enabled'], true);
      expect(
        visionFrame['summary'],
        '画面里有一杯咖啡和一台笔记本电脑。',
      );
      expect(visionFrame['evidence'], 'visual_unverified');
      expect(await f.messages.headSeq(_dm), before, reason: '视觉不得入历史');

      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(
        f.brain.requests.last['visionSummary'],
        '画面里有一杯咖啡和一台笔记本电脑。',
      );
      await session.socket.endPeer();
      await session.done;
    });

    test('contextual vision port receives the call owner/AI', () async {
      final vision = _ContextualTestVision(summary: '上下文画面描述。');
      f = await _createFixture(vision: vision);
      final session = await _answerCall(f, 'c1');
      _sendVision(session.socket, _png());
      await f.idle('c1');
      expect(vision.calls, 1);
      expect(vision.owner, AccountId.parse(_owner));
      expect(vision.ai, _aiId);
      final frame = _payload(session.socket, VoiceHostFrameType.vision);
      expect(frame['summary'], '上下文画面描述。');
      expect(frame['evidence'], 'visual_unverified');
      await session.socket.endPeer();
      await session.done;
    });

    test('no vision configured → evidence unavailable, voice still works',
        () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      _sendVision(session.socket, _png());
      await f.idle('c1');
      final visionFrame = _payload(session.socket, VoiceHostFrameType.vision);
      expect(visionFrame['enabled'], true);
      expect(visionFrame['evidence'], 'unavailable');
      expect(visionFrame.containsKey('summary'), isFalse);
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(_types(session.socket), contains(VoiceHostFrameType.speech));
      await session.socket.endPeer();
      await session.done;
    });

    test('describer failure → evidence unavailable, never fabricated',
        () async {
      final vision = _TestVision(fail: true);
      f = await _createFixture(vision: vision);
      final session = await _answerCall(f, 'c1');
      _sendVision(session.socket, _png());
      await f.idle('c1');
      expect(vision.calls, 1);
      final visionFrame = _payload(session.socket, VoiceHostFrameType.vision);
      expect(visionFrame['enabled'], true);
      expect(visionFrame['evidence'], 'unavailable');
      expect(visionFrame.containsKey('summary'), isFalse);
      await session.socket.endPeer();
      await session.done;
    });

    test('bad frame → evidence unavailable and call stays alive', () async {
      f = await _createFixture(vision: _TestVision());
      final session = await _answerCall(f, 'c1');
      final junk = Uint8List.fromList(List<int>.generate(512, (i) => 7));
      _sendVision(session.socket, junk);
      await f.idle('c1');
      final visionFrame = _payload(session.socket, VoiceHostFrameType.vision);
      expect(visionFrame['evidence'], 'unavailable');
      expect(session.socket.closeCode, isNull);
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      expect(_types(session.socket), contains(VoiceHostFrameType.speech));
      await session.socket.endPeer();
      await session.done;
    });

    test('declared long edge mismatch is rejected', () async {
      f = await _createFixture(vision: _TestVision());
      final session = await _answerCall(f, 'c1');
      final image = _png(width: 512, height: 320);
      _sendVision(session.socket, image, longEdge: 1280);
      await f.idle('c1');
      expect(
        _payload(session.socket, VoiceHostFrameType.vision)['evidence'],
        'unavailable',
      );
      await session.socket.endPeer();
      await session.done;
    });

    test('enabled:false acknowledges without a data body', () async {
      f = await _createFixture(vision: _TestVision());
      final session = await _answerCall(f, 'c1');
      _send(session.socket, VoiceClientFrameType.callVision, <String, Object?>{
        'enabled': false,
      });
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.vision),
        'vision ack',
      );
      expect(
        _payload(session.socket, VoiceHostFrameType.vision)['enabled'],
        false,
      );
      // 没有期待数据体，随后控制帧必须仍被正常处理。
      _send(session.socket, VoiceClientFrameType.ping, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.pong),
        'pong',
      );
      expect(session.socket.closeCode, isNull);
      await session.socket.endPeer();
      await session.done;
    });
  });

  group('summary card', () {
    test('call.end appends kind=card with full body and sends summary',
        () async {
      final longText = '这' * 120;
      f = await _createFixture(asrText: longText);
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      f.clock.advance(const Duration(seconds: 5));
      _send(session.socket, VoiceClientFrameType.callEnd, const {});
      await f.waitFor(() => session.socket.closeCode == 1000, 'close 1000');
      await session.done;

      final summary = _payload(session.socket, VoiceHostFrameType.summary);
      expect(summary['durationMs'], 5000);
      expect(summary['voiceRevision'], 1);
      expect(summary['visionEvidence'], 'unavailable');
      expect((summary['topic']! as String).runes.length, 80);
      expect(summary['messageId'], isA<String>());

      final page = await f.messages.since(conversationId: _dm, afterSeq: 0);
      expect(page.value.messages, hasLength(1));
      final message = page.value.messages.single;
      expect(message.kind, MessageKind.card);
      expect(message.senderId, _aiAccount);
      expect(message.clientMsgId, 'call-summary:c1');
      expect(message.messageId, summary['messageId']);
      final body = message.body;
      expect(body['type'], 'call');
      expect(body['callId'], 'c1');
      expect(body['durationMs'], 5000);
      expect(body['topic'], longText.runes.take(80).map(String.fromCharCode).join());
      expect(body['visionEvidence'], 'unavailable');
      expect(body['voiceRevision'], 1);
      expect(message.body.length, 6);
    });

    test('clientMsgId is idempotent when a card already exists', () async {
      f = await _createFixture();
      final preexisting = await f.messages.append(
        conversationId: _dm,
        senderId: _aiAccount,
        clientMsgId: 'call-summary:c1',
        kind: MessageKind.card,
        body: const <String, Object?>{'type': 'call', 'callId': 'c1'},
      );
      expect(preexisting.isOk, isTrue);
      final session = await _answerCall(f, 'c1');
      _send(session.socket, VoiceClientFrameType.callEnd, const {});
      await f.waitFor(() => session.socket.closeCode == 1000, 'close 1000');
      await session.done;
      final summary = _payload(session.socket, VoiceHostFrameType.summary);
      expect(summary['messageId'], preexisting.value.message.messageId);
      final page = await f.messages.since(conversationId: _dm, afterSeq: 0);
      expect(page.value.messages, hasLength(1));
    });

    test('ringing end without answer writes no card and sends no summary',
        () async {
      f = await _createFixture();
      await _startCall(f, 'c1');
      final session = f.openSession('c1');
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.ready),
        'ready',
      );
      _send(session.socket, VoiceClientFrameType.callEnd, const {});
      await f.waitFor(() => session.socket.closeCode == 1000, 'close 1000');
      await session.done;
      final types = _types(session.socket);
      expect(types, isNot(contains(VoiceHostFrameType.summary)));
      expect(_payload(session.socket, VoiceHostFrameType.state)['state'], 'ended');
      final page = await f.messages.since(conversationId: _dm, afterSeq: 0);
      expect(page.value.messages, isEmpty);
      expect((await f.calls.get(callId: 'c1')).value.state, CallState.ended);
    });

    test('no DM conversation → error, not a crash', () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      await f.db.execute('DELETE FROM direct_conversations');
      _send(session.socket, VoiceClientFrameType.callEnd, const {});
      await f.waitFor(
        () => _types(session.socket).contains(VoiceHostFrameType.error),
        'error',
      );
      expect(
        _payload(session.socket, VoiceHostFrameType.error)['code'],
        'notFound',
      );
      await f.waitFor(() => session.socket.closeCode == 1008, 'close 1008');
      await session.done;
      expect((await f.calls.get(callId: 'c1')).value.state, CallState.ended);
    });

    test('reply path without DM degrades with error', () async {
      f = await _createFixture();
      final session = await _answerCall(f, 'c1');
      await f.db.execute('DELETE FROM direct_conversations');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      final errors = _payloads(session.socket, VoiceHostFrameType.error);
      expect(errors.single['code'], 'modelUnavailable');
      expect(f.brain.calls, 0);
      await session.socket.endPeer();
      await session.done;
    });

    test('no new files or audio artifacts are written under the data dir',
        () async {
      f = await _createFixture();
      final before = <String>{
        for (final entity in f.directory.listSync(recursive: true))
          entity.uri.pathSegments.last,
      };
      final session = await _answerCall(f, 'c1');
      _sendUtterance(session.socket, _wav());
      await f.idle('c1');
      _send(session.socket, VoiceClientFrameType.callEnd, const {});
      await f.waitFor(() => session.socket.closeCode == 1000, 'close 1000');
      await session.done;
      final after = <String>{
        for (final entity in f.directory.listSync(recursive: true))
          entity.uri.pathSegments.last,
      };
      expect(after, before, reason: '不得新增音频/帧图文件');
      for (final name in after) {
        final lower = name.toLowerCase();
        for (final suffix in const <String>[
          '.wav',
          '.mp3',
          '.m4a',
          '.opus',
          '.jpg',
          '.jpeg',
          '.png',
        ]) {
          expect(lower.endsWith(suffix), isFalse, reason: '落盘了 $name');
        }
      }
    });
  });
}

Future<_Fixture> _createFixture({
  bool ttsAvailable = true,
  _TestTts? tts,
  _TestBrain? brain,
  VisionUnderstanding? vision,
  String asrText = '你好呀',
  bool asrAvailable = true,
  List<Migration>? migrations,
  _CallGatewayBuilder? gatewayBuilder,
}) => _Fixture.create(
  ttsAvailable: ttsAvailable,
  tts: tts,
  brain: brain,
  vision: vision,
  asrText: asrText,
  asrAvailable: asrAvailable,
  migrations: migrations,
  gatewayBuilder: gatewayBuilder,
);
