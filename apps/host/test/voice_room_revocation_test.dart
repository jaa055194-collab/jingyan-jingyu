/// A-03 回归（审计 P0）：群成员被移除 / 账号被停用后，既有语音房 WebSocket
/// 不得再接收任何音频或参与者事件。
///
/// 全部用例跑在默认宿主装配（buildHost）+ 真实 loopback HTTP/WS 上：
/// * 移除/停用/退群走真实 HTTP 路由（ConversationService / AccountsDomain）；
/// * 另有直接改库变体，证明发言/广播前的帧级复验兜底（不依赖钩子）；
/// * 断言“下一帧不得送达”用留在房内的第二名成员作活性见证，排除空断言。
///
/// 静音：只断言字节与帧，不调用真实播放、不触外网、不用真实厂商。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'rev-owner';
const _member = 'rev-member';
const _member2 = 'rev-member-two';
const _admin = 'rev-admin';
const _ai = 'rev-ai';
const _group = 'rev-group';

String _roomPath([String conversation = _group]) =>
    Routes.voiceRoomStream.replaceAll('{conversationId}', conversation);

Uint8List _wav({int samples = 3200}) {
  final pcm = Uint8List.fromList(
    List<int>.generate(samples, (index) => index % 256),
  );
  Uint8List u32(int value) =>
      (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List();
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

/// 真实 WebSocket 客户端：记录控制帧/二进制帧与关闭码。
class _WsClient {
  _WsClient(this.socket);

  final WebSocket socket;
  final List<VoiceControlFrame> control = <VoiceControlFrame>[];
  final List<List<int>> binary = <List<int>>[];
  final Completer<void> closed = Completer<void>();
  int? closeCode;

  static Future<_WsClient> connect(
    int port,
    String token, {
    String conversation = _group,
  }) async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:$port${_roomPath(conversation)}',
      headers: {'authorization': 'Bearer $token'},
    );
    final client = _WsClient(socket);
    socket.listen(
      (data) {
        if (data is String) {
          final decoded = decodeVoiceControlFrame(
            data,
            allowedTypes: VoiceHostFrameType.all,
          );
          if (decoded.isOk) client.control.add(decoded.value);
        } else if (data is List<int>) {
          client.binary.add(data);
        }
      },
      onDone: () {
        client.closeCode = socket.closeCode;
        if (!client.closed.isCompleted) client.closed.complete();
      },
      onError: (Object _) {
        if (!client.closed.isCompleted) client.closed.complete();
      },
      cancelOnError: true,
    );
    return client;
  }

  int countOf(String type) =>
      control.where((frame) => frame.type == type).length;

  bool get isActive => control.any(
    (frame) =>
        frame.type == VoiceHostFrameType.state &&
        frame.payload['state'] == 'active',
  );

  Future<void> join() => _send(VoiceClientFrameType.roomJoin, const {});

  Future<void> speak(Uint8List wav) async {
    await _send(VoiceClientFrameType.roomSpeak, {
      'mime': 'audio/wav',
      'size': wav.length,
    });
    socket.add(wav);
  }

  Future<void> _send(String type, Map<String, Object?> payload) async {
    socket.add(encodeVoiceControlFrame(type: type, payload: payload));
  }

  Future<void> finish() async {
    try {
      await socket.close();
    } catch (_) {
      // 已被宿主关闭。
    }
  }
}

void main() {
  late Directory directory;
  late FakeClock clock;
  late Host host;
  late HttpServer server;
  late Future<void> serving;
  late Database db;
  late HttpClient http;
  late Map<String, String> tokens;
  final List<_WsClient> clients = <_WsClient>[];

  Future<void> waitFor(
    bool Function() condition, {
    String reason = '条件等待超时',
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<({int status, Map<String, Object?> body})> call(
    String method,
    String path, {
    String? token,
    Object? body,
  }) async {
    final request = await http.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.port}$path'),
    );
    request.followRedirects = false;
    if (token != null) request.headers.set('authorization', 'Bearer $token');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(body)));
    }
    final response = await request.close();
    final bytes = await response.expand((chunk) => chunk).toList();
    final decoded = bytes.isEmpty
        ? <String, Object?>{}
        : (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
    return (status: response.statusCode, body: decoded);
  }

  Future<_WsClient> connect(String actor) async {
    final client = await _WsClient.connect(server.port, tokens[actor]!);
    clients.add(client);
    await waitFor(
      () => client.countOf(VoiceHostFrameType.ready) > 0,
      reason: '$actor 未收到 ready',
    );
    return client;
  }

  Future<void> joinRoom(_WsClient client) async {
    await client.join();
    await waitFor(() => client.isActive, reason: '未完成 join');
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('voice-revocation-');
    clock = FakeClock(DateTime.utc(2026, 12, 4, 12));
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    serving = serve(server, host.pipeline, voiceStreams: host.voiceStreams);
    db = host.registry.services.get<Database>();
    http = HttpClient()..findProxy = ((_) => 'DIRECT');
    clients.clear();

    final now = clock.now().millisecondsSinceEpoch;
    String digest(String value) =>
        sha256.convert(utf8.encode(value)).toString();
    final random = Random.secure();
    tokens = <String, String>{};
    await host.auth.store.transaction((state) {
      for (final actor in [_owner, _member, _member2, _admin, _ai]) {
        final token = base64UrlEncode(
          List.generate(16, (_) => random.nextInt(256)),
        ).replaceAll('=', '');
        tokens[actor] = token;
        state.accounts[actor] = {
          'id': actor,
          'displayName': 'Synthetic $actor',
          'kind': actor == _ai ? 'ai' : 'human',
          'operator': actor == _ai ? _owner : null,
          'isAdmin': actor == _admin,
          'disabled': false,
          'passwordHash': actor == _ai ? null : 'unused-fixture',
          'failedPasswords': 0,
          'lockedUntil': 0,
        };
        state.devices['$actor-device'] = {
          'id': '$actor-device',
          'account': actor,
          'deviceName': 'synthetic-device',
          'accessHash': digest(token),
          'refreshHash': digest('refresh-$token'),
          'accessExpires': now + const Duration(days: 30).inMilliseconds,
          'refreshExpires': now + const Duration(days: 60).inMilliseconds,
          'lastUsedAt': now,
        };
      }
      return null;
    });
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      'rev-profile',
      _ai,
    ]);
    await db.execute(
      "INSERT INTO social_conversations VALUES (?, ?, '撤权群', 'all', 0)",
      [_group, _owner],
    );
    for (final actor in [_owner, _member, _member2, _ai]) {
      await db.execute('INSERT INTO social_members VALUES (?, ?, 0, 1)', [
        _group,
        actor,
      ]);
    }
  });

  tearDown(() async {
    for (final client in clients) {
      await client.finish();
    }
    http.close(force: true);
    await server.close(force: true);
    await serving;
    final errors = await host.shutdown();
    expect(errors, isEmpty);
    await directory.delete(recursive: true);
  });

  test(
    'removed member receives no further frames and old socket is closed',
    () async {
      final owner = await connect(_owner);
      final member = await connect(_member);
      final witness = await connect(_member2);
      await joinRoom(owner);
      await joinRoom(member);
      await joinRoom(witness);

      // 基线：移除前 relay 正常工作（证明断言不是空转）。
      await owner.speak(_wav());
      await waitFor(
        () =>
            member.countOf(VoiceHostFrameType.roomSpeech) >= 1 &&
            member.binary.isNotEmpty,
        reason: '移除前基线转发失败',
      );
      final speechBefore = member.countOf(VoiceHostFrameType.roomSpeech);
      final binaryBefore = member.binary.length;

      // 真实 HTTP 路由移除成员。
      final removed = await call(
        'DELETE',
        Routes.groupMember
            .replaceAll('{conversationId}', _group)
            .replaceAll('{accountId}', _member),
        token: tokens[_owner],
      );
      expect(removed.status, 200);

      // 主动关闭：旧 WebSocket 必须被宿主断开。
      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('移除成员后既有语音连接未被关闭'),
      );
      expect(member.closeCode, 1008);

      // 下一帧不得送达；见证成员仍正常收到，证明房间还活着。
      await owner.speak(_wav());
      await waitFor(
        () => witness.binary.length >= 2,
        reason: '见证成员未收到第二帧（房间relay异常）',
      );
      expect(member.countOf(VoiceHostFrameType.roomSpeech), speechBefore);
      expect(member.binary.length, binaryBefore);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'admin account disable closes the voice socket and blocks delivery',
    () async {
      final owner = await connect(_owner);
      final member = await connect(_member);
      final witness = await connect(_member2);
      await joinRoom(owner);
      await joinRoom(member);
      await joinRoom(witness);

      await owner.speak(_wav());
      await waitFor(
        () => member.binary.isNotEmpty,
        reason: '停用前基线转发失败',
      );
      final speechBefore = member.countOf(VoiceHostFrameType.roomSpeech);
      final binaryBefore = member.binary.length;

      final disabled = await call(
        'POST',
        Routes.adminAccountDisable.replaceAll('{accountId}', _member),
        token: tokens[_admin],
      );
      expect(disabled.status, 200);

      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('账号停用后既有语音连接未被关闭'),
      );
      expect(member.closeCode, 1008);

      await owner.speak(_wav());
      await waitFor(
        () => witness.binary.length >= 2,
        reason: '见证成员未收到第二帧',
      );
      expect(member.countOf(VoiceHostFrameType.roomSpeech), speechBefore);
      expect(member.binary.length, binaryBefore);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'removeOwnAi closes the AI voice socket (transactionWithAudit path)',
    () async {
      final owner = await connect(_owner);
      final ai = await connect(_ai);
      final witness = await connect(_member2);
      await joinRoom(owner);
      await joinRoom(ai);
      await joinRoom(witness);

      await owner.speak(_wav());
      await waitFor(() => ai.binary.isNotEmpty, reason: 'AI 基线转发失败');
      final speechBefore = ai.countOf(VoiceHostFrameType.roomSpeech);
      final binaryBefore = ai.binary.length;

      final removed = await call(
        'DELETE',
        Routes.ownAiAccount.replaceAll('{accountId}', _ai),
        token: tokens[_owner],
      );
      expect(removed.status, 200);

      await ai.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('removeOwnAi 后 AI 语音连接未被关闭'),
      );
      expect(ai.closeCode, 1008);

      await owner.speak(_wav());
      await waitFor(
        () => witness.binary.length >= 2,
        reason: '见证成员未收到第二帧',
      );
      expect(ai.countOf(VoiceHostFrameType.roomSpeech), speechBefore);
      expect(ai.binary.length, binaryBefore);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'direct DB membership delete is caught by per-frame revalidation',
    () async {
      final owner = await connect(_owner);
      final member = await connect(_member);
      final witness = await connect(_member2);
      await joinRoom(owner);
      await joinRoom(member);
      await joinRoom(witness);

      await owner.speak(_wav());
      await waitFor(
        () => member.binary.isNotEmpty,
        reason: '删行前基线转发失败',
      );
      final speechBefore = member.countOf(VoiceHostFrameType.roomSpeech);
      final binaryBefore = member.binary.length;

      // 绕过 ConversationService 钩子直接删行：帧级复验必须兜底。
      await db.execute(
        'DELETE FROM social_members WHERE conversation_id = ? AND account_id = ?',
        [_group, _member],
      );

      await owner.speak(_wav());
      await waitFor(
        () => witness.binary.length >= 2,
        reason: '见证成员未收到第二帧',
      );
      expect(
        member.countOf(VoiceHostFrameType.roomSpeech),
        speechBefore,
        reason: '成员行已删除，下一帧仍被送达',
      );
      expect(member.binary.length, binaryBefore);
      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('复验失败后未关闭被移除成员连接'),
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'join after removal is refused and closes the socket',
    () async {
      final owner = await connect(_owner);
      await joinRoom(owner);
      // member 只建连、尚未 join。
      final member = await connect(_member);

      final removed = await call(
        'DELETE',
        Routes.groupMember
            .replaceAll('{conversationId}', _group)
            .replaceAll('{accountId}', _member),
        token: tokens[_owner],
      );
      expect(removed.status, 200);

      // 移除后尝试 join：必须被拒绝并关闭，而不是进入房间。
      await member.join();
      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('被移除成员 join 未被拒绝关闭'),
      );
      expect(member.isActive, isFalse);
      expect(member.countOf(VoiceHostFrameType.participants), 0);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'disabled sender speech is not relayed (sender-side revalidation)',
    () async {
      final owner = await connect(_owner);
      final member = await connect(_member);
      await joinRoom(owner);
      await joinRoom(member);

      // 直接改库停用（绕过账号钩子）：发言前复验必须拒绝转发。
      await db.execute(
        'UPDATE account SET disabled = 1 WHERE id = ?',
        [_member],
      );

      await member.speak(_wav());
      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('停用账号发言未被拒绝关闭'),
      );
      // 给宿主一点时间：若错误地转发，owner 会收到音频。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(owner.countOf(VoiceHostFrameType.roomSpeech), 0);
      expect(owner.binary, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'self leave closes own voice socket and stops delivery',
    () async {
      final owner = await connect(_owner);
      final member = await connect(_member);
      final witness = await connect(_member2);
      await joinRoom(owner);
      await joinRoom(member);
      await joinRoom(witness);

      await owner.speak(_wav());
      await waitFor(
        () => member.binary.isNotEmpty,
        reason: '退群前基线转发失败',
      );
      final speechBefore = member.countOf(VoiceHostFrameType.roomSpeech);
      final binaryBefore = member.binary.length;

      final left = await call(
        'POST',
        Routes.groupLeave.replaceAll('{conversationId}', _group),
        token: tokens[_member],
      );
      expect(left.status, 200);

      await member.closed.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => fail('退群后既有语音连接未被关闭'),
      );

      await owner.speak(_wav());
      await waitFor(
        () => witness.binary.length >= 2,
        reason: '见证成员未收到第二帧',
      );
      expect(member.countOf(VoiceHostFrameType.roomSpeech), speechBefore);
      expect(member.binary.length, binaryBefore);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}