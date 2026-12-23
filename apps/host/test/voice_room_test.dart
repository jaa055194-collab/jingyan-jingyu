// 群语音房（FR-34 / AC-21）宿主契约测试。
//
// 真实 SQLite + 真实 AES-GCM 列加密 + 真实 Router/Pipeline/认证；只把不可控的
// 外部依赖（WebSocket 连接、ASR/TTS 厂商、文本大脑）换成可控 Fake。
//
// 覆盖：
// * 成员授权（非成员/不存在/停用账号 404），房间进出 participants 广播，
//   断线自动 leave，同一账号重复 join 幂等；
// * room.speak 字节原样转发给房内其他成员；宿主数据目录不产生音频文件，
//   也从不写消息（注入的 MessageStore 一被调用就失败）；
// * AI 旁听可写 pending 候选：DB 原始列无明文（AES-GCM 密文），ASR 失败静默
//   降级且不影响转发；
// * 点名 AI：成功时 transcript + speech + 音频字节；房间 10 秒限流；无 brain /
//   模型失败 / TTS 失败一律诚实 `model_unavailable`，绝不伪造；群主名下没有
//   可用 AI 时 REST 404 / WS `not_found`；多个群主 AI 时按 accountId 取第一个；
// * 旁听开关仅群主可改；候选列表/裁决仅群主可读（其他成员 404），裁决只改
//   状态、不注入记忆/消息；
// * 无人满 5 分钟惰性挂起并清空内存，重新 join 唤醒。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/call_media.dart';
import 'package:jingyu_host/src/voice/sqlite_voice_profiles.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_migrations.dart';
import 'package:jingyu_host/src/voice/voice_rooms.dart';
import 'package:jingyu_host/src/voice/voice_stream.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _conversation = 'group-voice';
const _password = 'test-password-long';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async =>
      'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

/// 语音房绝不允许写消息；任何一次调用都让测试立即失败。
class _ForbiddenMessageStore implements MessageStore {
  static Never _denied() => throw StateError('语音房不得写/读消息');

  @override
  Future<Result<AppendResult>> append({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  }) async => _denied();

  @override
  Future<Result<SyncPage>> since({
    required String conversationId,
    required int afterSeq,
    int limit = 200,
  }) async => _denied();

  @override
  Future<int> ack({
    required String conversationId,
    required String deviceId,
    required int seq,
    String? accountId,
  }) async => _denied();

  @override
  Future<int> accountReadSeq({
    required String conversationId,
    required String accountId,
  }) async => _denied();

  @override
  Future<int> headSeq(String conversationId) async => _denied();

  @override
  Future<Result<StoredMessage>> read({
    required String conversationId,
    required String messageId,
  }) async => _denied();

  @override
  Future<Result<RecallResult>> recall({
    required String conversationId,
    required String messageId,
    required String senderId,
    int? expectedRefRevision,
  }) async => _denied();

  @override
  Future<Result<RevisionPage>> changesSince({
    required String conversationId,
    required int afterRevision,
    int limit = 200,
    int minSeq = 1,
  }) async => _denied();

  @override
  Future<int> revision(String conversationId) async => _denied();

  @override
  Future<Result<EditResult>> edit({
    required String conversationId,
    required String messageId,
    required String senderId,
    required Map<String, Object?> body,
  }) async => _denied();

  @override
  Future<Result<List<EditVersion>>> editHistory({
    required String conversationId,
    required String messageId,
  }) async => _denied();
}

/// 有音频字节的假 TTS（vendorKey 模拟真实适配器，响应里必须永不出现）。
class _AudioTts implements TtsAdapter {
  static final Uint8List audio = Uint8List.fromList(const [
    0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // ID3
    0xFF, 0xFB, 0x90, 0x64, 0x00, 0x01, 0x02, 0x03, // MPEG frame
  ]);

  bool available = true;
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
    requests.add({'text': text, 'voiceId': voiceId});
    if (!available) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '厂商 TTS 不可用');
    }
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'tts-$calls',
        duration: const Duration(milliseconds: 1200),
        audio: audio,
        mimeType: 'audio/mpeg',
      ),
    );
  }
}

class _FakeBrain implements CallBrain {
  String replyText = '鲸鱼听见了。';
  bool available = true;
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
    requests.add({
      'ownerAccountId': ownerAccountId,
      'aiId': ai.value,
      'conversationId': conversationId,
      'userText': userText,
      'requestId': requestId,
    });
    if (!available) {
      return err<String>(FailureCode.modelUnavailable, '模型不可用');
    }
    return Ok<String>(replyText);
  }
}

class _FakeSocket implements VoiceSocket {
  final StreamController<Object?> _frames = StreamController<Object?>();
  final List<Object?> sent = <Object?>[];
  bool closed = false;
  int? closeCode;

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> sendText(String text) async => sent.add(text);

  @override
  Future<void> sendBytes(List<int> bytes) async =>
      sent.add(Uint8List.fromList(bytes));

  @override
  Future<void> close([int code = 1000, String reason = '']) async {
    closed = true;
    closeCode = code;
    // 服务端可能在处理帧的 await 链里调用 close；这里不能 await 控制器关闭，
    // 否则会等待当前监听回调结束而自我死锁。
    if (!_frames.isClosed) unawaited(_frames.close());
  }

  Future<void> push(Object? frame) async {
    if (!_frames.isClosed) _frames.add(frame);
  }

  /// 模拟对端断开（不经过服务端 close）。
  Future<void> finish() async {
    if (!_frames.isClosed) unawaited(_frames.close());
  }
}

Uint8List _wav({int samples = 3200}) {
  final pcm = Uint8List.fromList(
    List<int>.generate(samples, (index) => index % 256),
  );
  Uint8List u32(int value) => (ByteData(4)
        ..setUint32(0, value, Endian.little))
      .buffer
      .asUint8List();
  return (BytesBuilder()
        ..add(utf8.encode('RIFF'))
        ..add(u32(36 + pcm.length))
        ..add(utf8.encode('WAVE'))
        ..add(utf8.encode('fmt '))
        ..add(u32(16))
        ..add(Uint8List.fromList([1, 0]))
        ..add(Uint8List.fromList([1, 0]))
        ..add(u32(16000))
        ..add(u32(32000))
        ..add(Uint8List.fromList([2, 0]))
        ..add(Uint8List.fromList([16, 0]))
        ..add(utf8.encode('data'))
        ..add(u32(pcm.length))
        ..add(pcm))
      .takeBytes();
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late ColumnCipher cipher;
  late AccountsDomain accounts;
  late SqliteVoiceProfiles profiles;
  late VoiceGateway gateway;
  late _AudioTts tts;
  late FakeAsrAdapter asr;
  late _FakeBrain brain;
  late VoiceRoomService service;
  late Pipeline pipeline;
  late AccountId ownerId;
  late AccountId memberId;
  late AccountId outsiderId;
  late AccountId aiAccountId;
  late AccountId secondAiAccountId;
  late Map<String, String> tokens;
  late Map<String, String> displayNames;
  final List<_FakeSocket> sockets = <_FakeSocket>[];
  final List<Future<void>> sessionFutures = <Future<void>>[];

  String roomPath([String conversation = _conversation]) =>
      '/api/v1/conversations/$conversation/voice-room';
  String candidatesPath([String conversation = _conversation]) =>
      '${roomPath(conversation)}/candidates';
  String candidatePath(String candidateId, [String conversation = _conversation]) =>
      '${candidatesPath(conversation)}/$candidateId';
  String promptPath([String conversation = _conversation]) =>
      '${roomPath(conversation)}/ai-prompt';

  Future<void> pumpUntil(
    bool Function() condition, {
    String reason = '条件等待超时',
    int rounds = 500,
  }) async {
    for (var index = 0; index < rounds; index++) {
      if (condition()) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail(reason);
  }

  Future<void> settle() async {
    for (var index = 0; index < 20; index++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  List<VoiceControlFrame> hostFrames(_FakeSocket socket, [String? type]) {
    final frames = <VoiceControlFrame>[];
    for (final item in socket.sent) {
      if (item is! String) continue;
      final decoded = decodeVoiceControlFrame(
        item,
        allowedTypes: VoiceHostFrameType.all,
      );
      expect(decoded.isOk, isTrue, reason: '宿主下发了非法帧：$item');
      final frame = decoded.value;
      if (type == null || frame.type == type) frames.add(frame);
    }
    return frames;
  }

  VoiceControlFrame? lastFrame(_FakeSocket socket, String type) {
    final frames = hostFrames(socket, type);
    return frames.isEmpty ? null : frames.last;
  }

  List<Map<String, Object?>> participantsOf(_FakeSocket socket) {
    final frame = lastFrame(socket, VoiceHostFrameType.participants);
    if (frame == null) return const <Map<String, Object?>>[];
    final raw = frame.payload['participants'];
    if (raw is! List) return const <Map<String, Object?>>[];
    return [
      for (final item in raw)
        if (item is Map) item.cast<String, Object?>(),
    ];
  }

  List<Object?> binaryFrames(_FakeSocket socket) => [
    for (final item in socket.sent)
      if (item is List<int>) item,
  ];

  Future<_FakeSocket> connect(String accountId) async {
    final principal = Principal(accountId: accountId, deviceId: 'd-$accountId');
    final authorized = await service.authorize(
      principal: principal,
      pathParams: const {'conversationId': _conversation},
    );
    expect(authorized, isTrue);
    final socket = _FakeSocket();
    sockets.add(socket);
    sessionFutures.add(
      service
          .handleSession(
            socket: socket,
            principal: principal,
            pathParams: const {'conversationId': _conversation},
          )
          .timeout(const Duration(seconds: 10)),
    );
    await pumpUntil(
      () => hostFrames(socket, VoiceHostFrameType.ready).isNotEmpty,
      reason: '未收到 ready',
    );
    return socket;
  }

  Future<void> join(_FakeSocket socket, {int expected = 1}) async {
    await socket.push(
      encodeVoiceControlFrame(
        type: VoiceClientFrameType.roomJoin,
        payload: const <String, Object?>{},
      ),
    );
    await pumpUntil(
      () =>
          hostFrames(socket, VoiceHostFrameType.state)
              .any((frame) => frame.payload['state'] == 'active') &&
          participantsOf(socket).length >= expected,
      reason: '未完成 join',
    );
  }

  Future<void> leave(_FakeSocket socket) async {
    await socket.push(
      encodeVoiceControlFrame(
        type: VoiceClientFrameType.roomLeave,
        payload: const <String, Object?>{},
      ),
    );
    await pumpUntil(
      () => hostFrames(socket, VoiceHostFrameType.state)
          .any((frame) => frame.payload['state'] == 'idle'),
      reason: '未完成 leave',
    );
  }

  Future<void> speak(_FakeSocket socket, Uint8List wav) async {
    await socket.push(
      encodeVoiceControlFrame(
        type: VoiceClientFrameType.roomSpeak,
        payload: {'mime': 'audio/wav', 'size': wav.length},
      ),
    );
    await socket.push(wav);
    await settle();
  }

  Future<List<Map<String, Object?>>> candidates() =>
      db.query('SELECT * FROM voice_room_candidates');

  Future<void> waitForCandidates(int count) async {
    for (var index = 0; index < 500; index++) {
      if ((await candidates()).length >= count) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('旁听候选未落库');
  }

  Future<HostResponse> rest(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String> query = const {},
  }) {
    return pipeline.handle(
      HostRequest(
        method: method,
        path: path,
        body: body,
        query: query,
        headers: {
          if (token != null) 'authorization': 'Bearer $token',
        },
      ),
    );
  }

  Future<HostResponse> getJson(
    String path, {
    String? token,
    Map<String, String> query = const {},
  }) => rest('GET', path, token: token, query: query);

  Future<HostResponse> postJson(
    String path, {
    String? token,
    Object? body,
    Map<String, String> query = const {},
  }) => rest('POST', path, token: token, body: body, query: query);

  Future<VoiceRoomService> buildService({
    CallBrain? customBrain,
    MessageStore? messages,
  }) async => VoiceRoomService(
    database: db,
    clock: clock,
    cipher: cipher,
    voice: gateway,
    messages: messages ?? _ForbiddenMessageStore(),
    displayName: (accountId) async => displayNames[accountId],
    brain: customBrain,
    suspendAfter: const Duration(minutes: 5),
  );

  Future<HostResponse> callStatus({String? token}) =>
      getJson(roomPath(), token: token ?? tokens['owner']);

  setUp(() async {
    sockets.clear();
    sessionFutures.clear();
    directory = await Directory.systemTemp.createTemp('voice-room-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...socialMigrations,
        ...voiceMigrations,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 30, 12));
    cipher = AesGcmColumnCipher(List<int>.filled(32, 7));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    profiles = SqliteVoiceProfiles(database: db, clock: clock);
    tts = _AudioTts();
    asr = FakeAsrAdapter(text: '大家好，我是小明');
    gateway = VoiceGateway(
      profiles: profiles,
      tts: tts,
      asr: asr,
      clock: clock,
    );
    brain = _FakeBrain();
    tokens = <String, String>{};
    displayNames = <String, String>{};

    final admin = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: _password,
    )).value;
    tokens['admin'] = (await accounts.login(
      admin,
      _password,
      deviceName: 'admin device',
    )).value.accessToken;
    final adminScope = (await accounts.scope(tokens['admin']!)).value;
    Future<AccountId> human(String name) async {
      final id = (await adminScope.accounts.createHuman(
        displayName: name,
        password: _password,
      )).value;
      tokens[name] = (await accounts.login(
        id,
        _password,
        deviceName: '$name device',
      )).value.accessToken;
      return id;
    }

    ownerId = await human('owner');
    memberId = await human('member');
    outsiderId = await human('outsider');
    final ownerScope = (await accounts.scope(tokens['owner']!)).value;
    aiAccountId = (await ownerScope.accounts.createAi(
      operator: ownerId,
      displayName: '群AI',
    )).value;
    secondAiAccountId = (await ownerScope.accounts.createAi(
      operator: ownerId,
      displayName: '群AI二',
    )).value;
    await db.execute("INSERT INTO ai_profile (id, account_id) VALUES (?, ?)", [
      'ai-profile-1',
      aiAccountId.value,
    ]);
    await db.execute("INSERT INTO ai_profile (id, account_id) VALUES (?, ?)", [
      'ai-profile-2',
      secondAiAccountId.value,
    ]);
    await db.execute(
      "INSERT INTO social_conversations VALUES (?, ?, '鲸群', 'all', 0)",
      [_conversation, ownerId.value],
    );
    for (final accountId in [ownerId, memberId, aiAccountId, secondAiAccountId]) {
      await db.execute(
        'INSERT INTO social_members VALUES (?, ?, 0, 1)',
        [_conversation, accountId.value],
      );
    }
    displayNames[ownerId.value] = '群主';
    displayNames[outsiderId.value] = '路人';
    // member 故意不提供显示名：验证“已停用账号”诚实占位。

    await profiles.create(
      ai: AiId.parse('ai-profile-1'),
      provider: 'doubao',
      model: 'seed-tts-2.0',
      voiceId: 'speaker-owner',
      consentRef: 'consent-room',
      grantedBy: ownerId.value,
    );
    await profiles.create(
      ai: AiId.parse('ai-profile-2'),
      provider: 'doubao',
      model: 'seed-tts-2.0',
      voiceId: 'speaker-owner-two',
      consentRef: 'consent-room-two',
      grantedBy: ownerId.value,
    );

    service = await buildService(customBrain: brain);
    final router = Router();
    service.mountRoutes(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
  });

  tearDown(() async {
    for (final socket in sockets) {
      await socket.finish();
    }
    for (final future in sessionFutures) {
      await future;
    }
    await settle();
    await db.close();
    await directory.delete(recursive: true);
  });

  group('membership and status', () {
    test('authorize only admits active group members', () async {
      final owner = Principal(accountId: ownerId.value, deviceId: 'd-owner');
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const {'conversationId': _conversation},
        ),
        isTrue,
      );
      expect(
        await service.authorize(
          principal: Principal(accountId: outsiderId.value, deviceId: 'd'),
          pathParams: const {'conversationId': _conversation},
        ),
        isFalse,
      );
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const {'conversationId': 'missing'},
        ),
        isFalse,
      );
      expect(
        await service.authorize(
          principal: owner,
          pathParams: const {'conversationId': 'bad/id'},
        ),
        isFalse,
      );
      // 被停用账号视为非成员。
      final adminScope = (await accounts.scope(tokens['admin']!)).value;
      expect((await adminScope.accounts.disable(outsiderId)).isOk, isTrue);
      expect(
        await service.authorize(
          principal: Principal(accountId: outsiderId.value, deviceId: 'd'),
          pathParams: const {'conversationId': _conversation},
        ),
        isFalse,
      );
    });

    test('status shape for member, 404 for non-member, 401 anonymous', () async {
      final response = await callStatus();
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {
        'active',
        'mode',
        'listenEnabled',
        'participants',
      });
      expect(json['active'], isFalse);
      expect(json['mode'], 'push-to-talk');
      expect(json['listenEnabled'], isFalse);
      expect(json['participants'], isEmpty);

      expect((await callStatus(token: tokens['outsider']!)).status, 404);
      final ownerToken = tokens['owner'];
      expect(
        (await getJson(roomPath('missing'), token: ownerToken)).status,
        404,
      );
      expect(
        (await getJson(roomPath(), token: 'bad-token')).status,
        401,
      );
      expect(
        (await getJson(
          roomPath(),
          token: ownerToken,
          query: {'x': 'y'},
        )).status,
        400,
      );
      expect(
        (await rest(
          'GET',
          roomPath(),
          token: ownerToken,
          body: {'x': 1},
        )).status,
        400,
      );
    });

    test('join/leave broadcasts participants with honest display names', () async {
      final owner = await connect(ownerId.value);
      await join(owner);
      final initial = participantsOf(owner);
      expect(initial.length, 1);
      expect(initial.single['accountId'], ownerId.value);
      expect(initial.single['displayName'], '群主');
      expect(initial.single['muted'], isFalse);
      expect(initial.single['joinedAt'], isA<String>());

      final member = await connect(memberId.value);
      await join(member, expected: 2);
      await pumpUntil(() => participantsOf(owner).length == 2);
      final both = participantsOf(owner);
      // 同一 FakeClock 时刻加入时按 accountId 兜底排序，故只断言名字映射。
      final namesByAccount = {
        for (final entry in both) entry['accountId']: entry['displayName'],
      };
      expect(namesByAccount[ownerId.value], '群主');
      expect(
        namesByAccount[memberId.value],
        VoiceRoomService.disabledAccountName,
      );

      // 重复 join 幂等：不出现重复成员。
      await join(owner, expected: 2);
      expect(participantsOf(owner).length, 2);

      await leave(member);
      await pumpUntil(() => participantsOf(owner).length == 1);
      expect(participantsOf(owner).single['accountId'], ownerId.value);
      expect(lastFrame(member, VoiceHostFrameType.state)?.payload['state'], 'idle');
    });

    test('socket disconnect auto-leaves and keeps room within grace', () async {
      final owner = await connect(ownerId.value);
      await join(owner);
      await owner.finish();
      // handleSession 返回即代表 finally 里的自动 leave 已完成。
      await sessionFutures.last;
      await settle();
      final status = await callStatus();
      final json = status.json! as Map<String, Object?>;
      expect(json['active'], isTrue);
      expect(json['participants'], isEmpty);

      // 房间仍在宽限期：重新 join 直接唤醒同一个房间。
      final member = await connect(memberId.value);
      await join(member);
      expect(participantsOf(member).length, 1);
    });
  });

  group('room.speak relay', () {
    test('relays original WAV bytes to other members without writing', () async {
      final owner = await connect(ownerId.value);
      await join(owner);
      final member = await connect(memberId.value);
      await join(member, expected: 2);
      await pumpUntil(() => participantsOf(owner).length == 2);

      final wav = _wav();
      final ownerBinaryBefore = binaryFrames(owner).length;
      await speak(owner, wav);
      await pumpUntil(
        () => binaryFrames(member).isNotEmpty,
        reason: '其他成员未收到转发音频',
      );
      final speech = lastFrame(member, VoiceHostFrameType.roomSpeech)!;
      expect(speech.payload['fromAccountId'], ownerId.value);
      expect(speech.payload['mime'], 'audio/wav');
      expect(speech.payload['seq'], isA<int>());
      expect(binaryFrames(member).single, orderedEquals(wav));
      // 发送者自己不听自己的转发。
      expect(binaryFrames(owner).length, ownerBinaryBefore);

      // 房内音频不落盘：数据目录只有数据库文件。
      final audioFiles = directory
          .listSync(recursive: true)
          .whereType<File>()
          .map((file) => file.path.toLowerCase())
          .where(
            (path) =>
                path.endsWith('.wav') ||
                path.endsWith('.mp3') ||
                path.endsWith('.m4a') ||
                path.endsWith('.ogg') ||
                path.endsWith('.pcm') ||
                path.endsWith('.raw'),
          )
          .toList();
      expect(audioFiles, isEmpty);
      // 旁听默认关闭：不写任何候选。
      expect(await db.query('SELECT * FROM voice_room_candidates'), isEmpty);
    });

    test('rejects non-WAV, size mismatch and unknown frames', () async {
      final owner = await connect(ownerId.value);
      await join(owner);

      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomSpeak,
          payload: {'mime': 'audio/wav', 'size': 3},
        ),
      );
      await owner.push(Uint8List.fromList([1, 2, 3]));
      await pumpUntil(
        () => lastFrame(owner, VoiceHostFrameType.error) != null,
        reason: '坏音频未报错',
      );
      expect(
        lastFrame(owner, VoiceHostFrameType.error)!.payload['code'],
        'invalid_argument',
      );

      // 控制帧与二进制不成对：协议错误并关闭 1008。
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomJoin,
          payload: const {'extra': true},
        ),
      );
      await pumpUntil(() => owner.closed, reason: '非法 join 未关闭连接');
      expect(owner.closeCode, 1008);
    });

    test('room.speak without join is rejected', () async {
      final owner = await connect(ownerId.value);
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomSpeak,
          payload: {'mime': 'audio/wav', 'size': 1},
        ),
      );
      await owner.push(Uint8List.fromList([1]));
      await pumpUntil(
        () => lastFrame(owner, VoiceHostFrameType.error) != null,
      );
      expect(
        lastFrame(owner, VoiceHostFrameType.error)!.payload['code'],
        'not_joined',
      );
    });
  });

  group('AI listen candidates', () {
    Future<void> enableListen() async {
      final response = await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': true},
      );
      expect(response.status, 200);
      expect((response.json! as Map)['listenEnabled'], isTrue);
    }

    test('listen writes pending candidate with encrypted transcript only',
        () async {
      await enableListen();
      final owner = await connect(ownerId.value);
      await join(owner);
      final wav = _wav();
      await speak(owner, wav);
      await waitForCandidates(1);
      final rows = await candidates();
      expect(rows.length, 1);
      final row = rows.single;
      expect(row['status'], 'pending');
      expect(row['conversation_id'], _conversation);
      expect(row['speaker_account_id'], ownerId.value);
      final sealed = row['transcript']! as String;
      expect(sealed.startsWith('v1:'), isTrue);
      expect(sealed.contains('大家好'), isFalse);
      final opened = cipher.decrypt(
        sealed,
        aad: 'voiceRoom:transcript:${row['id']}',
      );
      expect(opened.value, '大家好，我是小明');
      expect(row['decided_by'], isNull);
      expect(row['decided_at'], isNull);
    });

    test('ASR failure silently degrades but relay still works', () async {
      await enableListen();
      asr.available = false;
      final owner = await connect(ownerId.value);
      await join(owner);
      final member = await connect(memberId.value);
      await join(member, expected: 2);
      await pumpUntil(() => participantsOf(owner).length == 2);
      final wav = _wav();
      await speak(owner, wav);
      await pumpUntil(() => binaryFrames(member).isNotEmpty);
      expect(binaryFrames(member).single, orderedEquals(wav));
      await settle();
      expect(await candidates(), isEmpty);
      // ASR 失败不影响房间状态。
      expect((await callStatus()).status, 200);
    });

    test('owner toggles listen; only owner allowed and row is unique', () async {
      final rejected = await postJson(
        roomPath(),
        token: tokens['member'],
        body: {'listenEnabled': true},
      );
      expect(rejected.status, 403);
      expect(
        (await postJson(
          roomPath(),
          token: tokens['outsider'],
          body: {'listenEnabled': true},
        )).status,
        404,
      );
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'listenEnabled': 'yes'},
        <String, Object?>{'listenEnabled': true, 'extra': 1},
      ]) {
        expect(
          (await postJson(
            roomPath(),
            token: tokens['owner'],
            body: body,
          )).status,
          400,
        );
      }
      expect(
        (await postJson(
          roomPath(),
          token: tokens['owner'],
          body: {'listenEnabled': true},
          query: {'x': '1'},
        )).status,
        400,
      );
      expect((await callStatus()).json! as Map<String, Object?>, containsPair(
        'listenEnabled',
        false,
      ));
      final enabled = await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': true},
      );
      expect(enabled.status, 200);
      expect((await callStatus()).json! as Map<String, Object?>, containsPair(
        'listenEnabled',
        true,
      ));
      await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': false},
      );
      final rows = await db.query('SELECT * FROM voice_rooms');
      expect(rows.length, 1);
      expect(rows.single['ai_listen'], 0);
    });
  });

  group('room AI prompt', () {
    Future<void> enableListen() async {
      final response = await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': true},
      );
      expect(response.status, 200);
    }

    test('success broadcasts transcript, speech and bytes with recent context',
        () async {
      await enableListen();
      final owner = await connect(ownerId.value);
      await join(owner);
      await speak(owner, _wav());
      await waitForCandidates(1);

      brain.replyText = '好的，我听到了。';
      tts.calls = 0;
      final controlPrefix = _controlCount(owner.sent, owner.sent.length);
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomAiPrompt,
          payload: {'text': '帮大家总结一下'},
        ),
      );
      await pumpUntil(() => binaryFrames(owner).isNotEmpty, reason: '未收到 AI 音频');
      final frames = hostFrames(owner).skip(controlPrefix);
      final transcript = frames.singleWhere(
        (frame) => frame.type == VoiceHostFrameType.transcript,
      );
      expect(transcript.payload['role'], 'ai');
      expect(transcript.payload['text'], '好的，我听到了。');
      expect(transcript.payload['final'], isTrue);
      final speech = frames.singleWhere(
        (frame) => frame.type == VoiceHostFrameType.speech,
      );
      expect(speech.payload['mime'], 'audio/mpeg');
      expect(speech.payload['text'], '好的，我听到了。');
      expect(speech.payload['mouth'], isEmpty);
      expect(binaryFrames(owner).single, orderedEquals(_AudioTts.audio));
      expect(tts.calls, 1);
      // 点名上下文只取“本人”的旁听转写。
      expect(brain.calls, 1);
      final userText = brain.requests.single['userText']! as String;
      expect(userText, contains('大家好，我是小明'));
      expect(userText, contains('帮大家总结一下'));
      expect(brain.requests.single['conversationId'], _conversation);
      // 默认群主 AI 按 accountId 排序取第一个。
      final expectedProfile = [aiAccountId.value, secondAiAccountId.value]
        ..sort();
      final expectedAi = expectedProfile.first == aiAccountId.value
          ? 'ai-profile-1'
          : 'ai-profile-2';
      expect(brain.requests.single['aiId'], expectedAi);
    });

    test('room rate limits one prompt per 10 seconds', () async {
      final owner = await connect(ownerId.value);
      await join(owner);
      Future<void> prompt() async {
        await owner.push(
          encodeVoiceControlFrame(
            type: VoiceClientFrameType.roomAiPrompt,
            payload: {'text': '在吗'},
          ),
        );
      }

      await prompt();
      await pumpUntil(() => brain.calls == 1);
      await settle();
      await prompt();
      await pumpUntil(
        () =>
            hostFrames(owner, VoiceHostFrameType.error)
                .any((frame) => frame.payload['code'] == 'rate_limited'),
        reason: '未触发点名限流',
      );
      expect(brain.calls, 1);
      clock.advance(const Duration(seconds: 10));
      await prompt();
      await pumpUntil(() => brain.calls == 2);
    });

    test('model unavailable is honest: no fake transcript or audio', () async {
      brain.available = false;
      final owner = await connect(ownerId.value);
      await join(owner);
      final before = owner.sent.length;
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomAiPrompt,
          payload: {'text': '在吗'},
        ),
      );
      await pumpUntil(
        () => lastFrame(owner, VoiceHostFrameType.error) != null,
      );
      expect(
        lastFrame(owner, VoiceHostFrameType.error)!.payload['code'],
        'model_unavailable',
      );
      expect(
        hostFrames(owner, VoiceHostFrameType.transcript),
        isEmpty,
      );
      expect(hostFrames(owner, VoiceHostFrameType.speech), isEmpty);
      expect(binaryFrames(owner), isEmpty);
      expect(owner.sent.length, greaterThan(before));
    });

    test('no brain or TTS failure never fabricates audio', () async {
      final noBrain = await buildService();
      final noBrainRouter = Router();
      noBrain.mountRoutes(noBrainRouter);
      final noBrainPipeline = Pipeline(
        router: noBrainRouter,
        authenticate: DbAuthenticator(accounts).call,
      );
      final response = await noBrainPipeline.handle(
        HostRequest(
          method: 'POST',
          path: promptPath(),
          body: {'text': '在吗'},
          headers: {'authorization': 'Bearer ${tokens['owner']}'},
        ),
      );
      expect(response.status, 503);
      expect((response.json! as Map)['error'], 'model_unavailable');

      clock.advance(const Duration(seconds: 11));
      tts.available = false;
      final fallback = await buildService(customBrain: brain);
      final fallbackRouter = Router();
      fallback.mountRoutes(fallbackRouter);
      final fallbackPipeline = Pipeline(
        router: fallbackRouter,
        authenticate: DbAuthenticator(accounts).call,
      );
      final ttsResponse = await fallbackPipeline.handle(
        HostRequest(
          method: 'POST',
          path: promptPath(),
          body: {'text': '在吗'},
          headers: {'authorization': 'Bearer ${tokens['owner']}'},
        ),
      );
      expect(ttsResponse.status, 503);
      expect(ttsResponse.encodeBody().contains('dataBase64'), isFalse);
    });

    test('missing group AI is not_found on WS and REST', () async {
      await db.execute(
        'DELETE FROM social_members WHERE conversation_id = ? AND account_id IN (?, ?)',
        [_conversation, aiAccountId.value, secondAiAccountId.value],
      );
      final owner = await connect(ownerId.value);
      await join(owner);
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomAiPrompt,
          payload: {'text': '在吗'},
        ),
      );
      await pumpUntil(
        () => lastFrame(owner, VoiceHostFrameType.error) != null,
      );
      expect(
        lastFrame(owner, VoiceHostFrameType.error)!.payload['code'],
        'not_found',
      );
      expect(brain.calls, 0);

      needClockAdvance(clock);
      final response = await postJson(
        promptPath(),
        token: tokens['owner'],
        body: {'text': '在吗'},
      );
      expect(response.status, 404);
    });

    test('strict prompt body and member-only access', () async {
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'text': ''},
        <String, Object?>{'text': '   '},
        <String, Object?>{'text': 123},
        <String, Object?>{'text': 'hi', 'extra': 1},
        <String, Object?>{'text': 'a' * 201},
        <String, Object?>{'text': 'line\nbreak'},
      ]) {
        expect(
          (await postJson(
            promptPath(),
            token: tokens['owner'],
            body: body,
          )).status,
          400,
          reason: 'body=$body',
        );
      }
      expect(
        (await postJson(
          promptPath(),
          token: tokens['outsider'],
          body: {'text': '在吗'},
        )).status,
        404,
      );
      expect(
        (await postJson(
          promptPath(),
          token: 'bad-token',
          body: {'text': '在吗'},
        )).status,
        401,
      );
    });

    test('REST prompt returns bounded speech envelope without vendor secrets',
        () async {
      final response = await postJson(
        promptPath(),
        token: tokens['owner'],
        body: {'text': '介绍一下自己'},
      );
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {'transcript', 'speech'});
      expect(json['transcript'], '鲸鱼听见了。');
      final speech = (json['speech']! as Map).cast<String, Object?>();
      expect(speech.keys.toSet(), {
        'mime',
        'size',
        'sha256',
        'dataBase64',
        'durationMs',
      });
      expect(speech['mime'], 'audio/mpeg');
      expect(speech['durationMs'], 1200);
      final bytes = base64Decode(speech['dataBase64']! as String);
      expect(bytes, orderedEquals(_AudioTts.audio));
      expect(speech['size'], bytes.length);
      expect(speech['sha256'], sha256.convert(bytes).toString());
      expect(response.encodeBody().contains('SECRET-VENDOR-KEY'), isFalse);
      expect(response.encodeBody().contains('apiKey'), isFalse);
      // 第二次立即点名触发房间级限流。
      expect(
        (await postJson(
          promptPath(),
          token: tokens['member'],
          body: {'text': '再介绍一下'},
        )).status,
        429,
      );
      clock.advance(const Duration(seconds: 10));
      expect(
        (await postJson(
          promptPath(),
          token: tokens['member'],
          body: {'text': '再介绍一下'},
        )).status,
        200,
      );
    });
  });

  group('candidates REST', () {
    Future<Map<String, Object?>> seedCandidate() async {
      final response = await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': true},
      );
      expect(response.status, 200);
      final owner = await connect(ownerId.value);
      await join(owner);
      await speak(owner, _wav());
      await waitForCandidates(1);
      final rows = await candidates();
      expect(rows, hasLength(1));
      return rows.single;
    }

    test('owner lists decrypted candidates, other members get 404', () async {
      final row = await seedCandidate();
      final response = await getJson(candidatesPath(), token: tokens['owner']);
      expect(response.status, 200);
      final json = response.json! as Map<String, Object?>;
      expect(json.keys.toSet(), {'items'});
      final items = (json['items']! as List).cast<Map<String, Object?>>();
      expect(items, hasLength(1));
      expect(items.single['id'], row['id']);
      expect(items.single['status'], 'pending');
      expect(items.single['speakerAccountId'], ownerId.value);
      expect(items.single['transcript'], '大家好，我是小明');
      expect(response.encodeBody().contains('v1:'), isFalse);
      expect(response.encodeBody().contains('transcript'), isTrue);

      expect(
        (await getJson(candidatesPath(), token: tokens['member'])).status,
        404,
      );
      expect(
        (await getJson(candidatesPath(), token: tokens['outsider'])).status,
        404,
      );
    });

    test('list query and body are strictly bounded', () async {
      for (final query in <Map<String, String>>[
        {'status': 'nope'},
        {'limit': '0'},
        {'limit': '51'},
        {'limit': 'x'},
        {'other': '1'},
        {'status': 'pending', 'limit': '20', 'extra': '1'},
      ]) {
        expect(
          (await getJson(candidatesPath(), token: tokens['owner'], query: query))
              .status,
          400,
          reason: 'query=$query',
        );
      }
      expect(
        (await rest(
          'GET',
          candidatesPath(),
          token: tokens['owner'],
          body: {'x': 1},
        )).status,
        400,
      );
      expect(
        (await getJson(candidatesPath(), token: tokens['owner'],
                query: {'status': 'confirmed'}))
            .status,
        200,
      );
      expect(
        ((await getJson(candidatesPath(), token: tokens['owner'])).json!
            as Map)['items'],
        isEmpty,
      );
    });

    test('only owner decides once; decision changes status only', () async {
      final row = await seedCandidate();
      final candidateId = row['id']! as String;

      expect(
        (await postJson(
          candidatePath(candidateId),
          token: tokens['member'],
          body: {'action': 'confirm'},
        )).status,
        403,
      );
      expect(
        (await postJson(
          candidatePath(candidateId),
          token: tokens['outsider'],
          body: {'action': 'confirm'},
        )).status,
        404,
      );
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'action': 'approve'},
        <String, Object?>{'action': 'confirm', 'extra': true},
      ]) {
        expect(
          (await postJson(
            candidatePath(candidateId),
            token: tokens['owner'],
            body: body,
          )).status,
          400,
        );
      }
      expect(
        (await postJson(
          candidatePath('missing-candidate'),
          token: tokens['owner'],
          body: {'action': 'confirm'},
        )).status,
        404,
      );

      final confirmed = await postJson(
        candidatePath(candidateId),
        token: tokens['owner'],
        body: {'action': 'confirm'},
      );
      expect(confirmed.status, 200);
      expect(confirmed.json, {'id': candidateId, 'status': 'confirmed'});
      final rowAfter = (await db.query(
        'SELECT * FROM voice_room_candidates WHERE id = ?',
        [candidateId],
      )).single;
      expect(rowAfter['status'], 'confirmed');
      expect(rowAfter['decided_by'], ownerId.value);
      expect(rowAfter['decided_at'], isA<String>());
      // 裁决不注入任何记忆/消息：候选表仍只有这一条，消息存储从未被调用。
      expect(await db.query('SELECT * FROM voice_room_candidates'), hasLength(1));

      expect(
        (await postJson(
          candidatePath(candidateId),
          token: tokens['owner'],
          body: {'action': 'discard'},
        )).status,
        409,
      );
    });

    test('candidate verdict is per conversation and audit is not faked', () async {
      // 另一个群的候选不能被本群群主裁决。
      final other = 'other-group';
      await db.execute(
        "INSERT INTO social_conversations VALUES (?, ?, '别的群', 'all', 0)",
        [other, ownerId.value],
      );
      await db.execute(
        'INSERT INTO social_members VALUES (?, ?, 0, 1)',
        [other, ownerId.value],
      );
      final candidateId = 'candidate-other';
      await db.execute(
        '''INSERT INTO voice_room_candidates
        (id, conversation_id, speaker_account_id, transcript, status, created_at)
        VALUES (?, ?, ?, ?, 'pending', ?)''',
        [
          candidateId,
          other,
          ownerId.value,
          cipher.encrypt('别的群的旁听', aad: 'voiceRoom:transcript:$candidateId'),
          clock.now().toUtc().toIso8601String(),
        ],
      );
      expect(
        (await postJson(
          candidatePath(candidateId),
          token: tokens['owner'],
          body: {'action': 'confirm'},
        )).status,
        404,
      );
      final otherResponse = await postJson(
        candidatePath(candidateId, other),
        token: tokens['owner'],
        body: {'action': 'discard'},
      );
      expect(otherResponse.status, 200);
      // 本切片不写审计行（没有群记忆/候选审计承诺）。
      expect(await db.query('SELECT * FROM audit_log'), isEmpty);
    });
  });

  group('suspend and wake', () {
    test('empty room suspends after five minutes and wakes a fresh room', () async {
      await postJson(
        roomPath(),
        token: tokens['owner'],
        body: {'listenEnabled': true},
      );
      final owner = await connect(ownerId.value);
      await join(owner);
      await speak(owner, _wav());
      await settle();
      await leave(owner);
      await owner.finish();
      await settle();

      clock.advance(const Duration(minutes: 4));
      var json = (await callStatus()).json! as Map<String, Object?>;
      expect(json['active'], isTrue);
      expect(json['participants'], isEmpty);

      clock.advance(const Duration(minutes: 2));
      json = (await callStatus()).json! as Map<String, Object?>;
      expect(json['active'], isFalse);
      expect(json['participants'], isEmpty);

      // 重新 join 唤醒；挂起清空后的房间不携带旧旁听上下文。
      final rejoined = await connect(ownerId.value);
      await join(rejoined);
      expect(participantsOf(rejoined).length, 1);
      await rejoined.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomAiPrompt,
          payload: {'text': '还记得刚才吗'},
        ),
      );
      await pumpUntil(() => brain.calls == 1);
      expect(brain.requests.single['userText'], '还记得刚才吗');
      expect((await callStatus()).json! as Map<String, Object?>, containsPair(
        'active',
        true,
      ));
    });

    test('explicit room.leave keeps the connection usable', () async {
      final owner = await connect(ownerId.value);
      await join(owner);
      await leave(owner);
      // 没重新 join 时说话会被拒绝，但连接仍可继续。
      await owner.push(
        encodeVoiceControlFrame(
          type: VoiceClientFrameType.roomSpeak,
          payload: {'mime': 'audio/wav', 'size': 1},
        ),
      );
      await owner.push(Uint8List.fromList([1]));
      await pumpUntil(() => lastFrame(owner, VoiceHostFrameType.error) != null);
      expect(owner.closed, isFalse);
      await join(owner);
      expect(participantsOf(owner).length, 1);
    });
  });
}

int _controlCount(List<Object?> sent, int before) {
  var count = 0;
  for (var index = 0; index < before && index < sent.length; index++) {
    if (sent[index] is String) count++;
  }
  return count;
}

/// 群 AI 缺失的测试需要跳过 10 秒房间节流（前面的 REST 调用可能已经记过）。
void needClockAdvance(FakeClock clock) {
  clock.advance(const Duration(seconds: 11));
}
