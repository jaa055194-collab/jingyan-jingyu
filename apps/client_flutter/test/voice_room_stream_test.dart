// 群语音房 WebSocket 客户端契约测试：本地假 HttpServer 提供 WS。
//
// 覆盖：Bearer 头与路径、ready/state/participants/transcript 严格解析、
// speech/room.speech 控制帧 + 二进制配对、协议错误 1008 关闭且不自动重连、
// 上行 join/leave/prompt/speak（先控制帧后 WAV 字节）、客户端本地校验。
// 全程不播放声音（本类只处理字节）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/voice_room_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

const _conversation = 'group-1';

Uint8List _wav() {
  final pcm = Uint8List.fromList(List<int>.generate(320, (index) => index % 256));
  Uint8List u32(int value) => (ByteData(4)..setUint32(0, value, Endian.little))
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
  late HttpServer server;
  late List<WebSocket> hostSockets;
  late List<Object?> hostFrames;
  late Completer<WebSocket> firstConnection;
  late List<(int?, String?)> hostCloses;
  String? authHeader;
  String? requestPath;
  late int upgrades;

  late VoiceRoomStream stream;
  late List<VoiceRoomEvent> events;
  late StreamSubscription<VoiceRoomEvent> subscription;

  Future<void> waitFor(
    bool Function() condition, {
    String reason = '等待超时',
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<WebSocket> host() => firstConnection.future.timeout(
    const Duration(seconds: 5),
  );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    hostSockets = <WebSocket>[];
    hostFrames = <Object?>[];
    hostCloses = <(int?, String?)>[];
    firstConnection = Completer<WebSocket>();
    upgrades = 0;
    authHeader = null;
    requestPath = null;
    server.listen((request) async {
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      authHeader = request.headers.value(HttpHeaders.authorizationHeader);
      requestPath = request.uri.path;
      final socket = await WebSocketTransformer.upgrade(request);
      upgrades++;
      hostSockets.add(socket);
      if (!firstConnection.isCompleted) firstConnection.complete(socket);
      socket.listen(
        (raw) => hostFrames.add(raw),
        onDone: () => hostCloses.add((socket.closeCode, socket.closeReason)),
      );
    });
    stream = VoiceRoomStream(
      base: Uri.parse('http://127.0.0.1:${server.port}'),
      accessToken: 'fixture-token',
      conversationId: _conversation,
    );
    events = <VoiceRoomEvent>[];
    subscription = stream.events.listen(events.add);
  });

  tearDown(() async {
    await subscription.cancel();
    await stream.close();
    for (final socket in hostSockets) {
      await socket.close();
    }
    await server.close(force: true);
  });

  void hostSend(String type, Map<String, Object?> payload) {
    hostSockets.last.add(
      encodeVoiceControlFrame(type: type, payload: payload),
    );
  }

  void hostSendBytes(List<int> bytes) => hostSockets.last.add(bytes);

  group('connect and downlink parsing', () {
    test('connects with bearer header and strict path', () async {
      expect(
        stream.uri.path,
        '/api/v1/conversations/$_conversation/voice-room/stream',
      );
      expect(stream.uri.scheme, 'ws');
      await stream.connect();
      await host();
      expect(stream.isConnected, isTrue);
      expect(authHeader, 'Bearer fixture-token');
      expect(requestPath, stream.uri.path);

      await host();
      hostSockets.last.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.ready,
          payload: {
            'conversationId': _conversation,
            'state': 'idle',
          },
        ),
      );
      await waitFor(() => events.whereType<VoiceRoomReady>().isNotEmpty);
      final ready = events.whereType<VoiceRoomReady>().single;
      expect(ready.conversationId, _conversation);
      expect(ready.state, 'idle');
    });

    test('parses state, participants and transcript strictly', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      hostSend(VoiceHostFrameType.state, {'state': 'active'});
      hostSend(VoiceHostFrameType.participants, {
        'participants': [
          {
            'accountId': 'owner-1',
            'displayName': '群主',
            'joinedAt': '2026-11-30T12:00:00.000Z',
            'muted': false,
          },
        ],
      });
      hostSend(VoiceHostFrameType.transcript, {
        'role': 'ai',
        'text': '鲸鱼听见了。',
        'seq': 1,
        'final': true,
      });
      await waitFor(() => events.length >= 3);
      expect(events.whereType<VoiceRoomStateChanged>().single.state, 'active');
      final participants = events
          .whereType<VoiceRoomParticipants>()
          .single
          .participants;
      expect(participants.single.accountId, 'owner-1');
      expect(participants.single.displayName, '群主');
      final transcript = events.whereType<VoiceRoomTranscript>().single;
      expect(transcript.role, 'ai');
      expect(transcript.text, '鲸鱼听见了。');
      expect(transcript.seq, 1);
    });

    test('pairs AI speech control frame with binary audio', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      final bytes = Uint8List.fromList(List<int>.generate(16, (index) => index));
      hostSend(VoiceHostFrameType.speech, {
        'seq': 2,
        'mime': 'audio/mpeg',
        'durationMs': 1200,
        'text': '好的',
        'mouth': const <double>[0.1, 0.4],
      });
      hostSendBytes(bytes);
      await waitFor(() => events.whereType<VoiceRoomSpeech>().isNotEmpty);
      final speech = events.whereType<VoiceRoomSpeech>().single;
      expect(speech.seq, 2);
      expect(speech.mime, 'audio/mpeg');
      expect(speech.durationMs, 1200);
      expect(speech.text, '好的');
      expect(speech.bytes, orderedEquals(bytes));
    });

    test('pairs relayed room speech with original WAV bytes', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      final wav = _wav();
      hostSend(VoiceHostFrameType.roomSpeech, {
        'fromAccountId': 'member-1',
        'seq': 3,
        'mime': 'audio/wav',
      });
      hostSendBytes(wav);
      await waitFor(
        () => events.whereType<VoiceRoomRelayedSpeech>().isNotEmpty,
      );
      final relayed = events.whereType<VoiceRoomRelayedSpeech>().single;
      expect(relayed.fromAccountId, 'member-1');
      expect(relayed.seq, 3);
      expect(relayed.mime, 'audio/wav');
      expect(relayed.bytes, orderedEquals(wav));
    });

    test('maps host error frames to honest codes', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      hostSend(VoiceHostFrameType.error, {'code': 'rate_limited'});
      await waitFor(() => events.whereType<VoiceRoomFailure>().isNotEmpty);
      expect(events.whereType<VoiceRoomFailure>().single.code, 'rate_limited');
    });

    test('rejects bad frame payloads and closes with 1008, no reconnect',
        () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      hostSend(VoiceHostFrameType.transcript, {
        'role': 'system',
        'text': 'bad',
        'seq': 1,
        'final': true,
      });
      await waitFor(() => events.whereType<VoiceRoomFailure>().isNotEmpty);
      expect(
        events.whereType<VoiceRoomFailure>().single.code,
        'protocol_error',
      );
      await waitFor(() => hostCloses.isNotEmpty);
      expect(hostCloses.single.$1, 1008);
      expect(stream.isConnected, isFalse);
      await waitFor(() => events.whereType<VoiceRoomDisconnected>().isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(upgrades, 1);
    });

    test('unexpected binary frame is a protocol error', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      hostSendBytes([1, 2, 3]);
      await waitFor(() => events.whereType<VoiceRoomFailure>().isNotEmpty);
      expect(
        events.whereType<VoiceRoomFailure>().single.code,
        'protocol_error',
      );
    });

    test('server close reports disconnect without auto reconnect', () async {
      await stream.connect();
      final hostSocket = await host();
      await hostSocket.close(1000, 'bye');
      await waitFor(
        () => events.whereType<VoiceRoomDisconnected>().isNotEmpty,
      );
      expect(stream.isConnected, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(upgrades, 1);
    });
  });

  group('uplink', () {
    test('sends join/leave/prompt and speak control+binary in order', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      final wav = _wav();
      await stream.joinRoom();
      await stream.leaveRoom();
      await stream.promptAi('  介绍  ');
      await stream.speak(wav);
      await waitFor(() => hostFrames.length == 5, reason: '上行帧数量不足');

      final types = <String>[];
      for (final raw in hostFrames) {
        if (raw is! String) continue;
        final decoded = decodeVoiceControlFrame(
          raw,
          allowedTypes: VoiceClientFrameType.all,
        );
        expect(decoded.isOk, isTrue);
        types.add(decoded.value.type);
        if (decoded.value.type == VoiceClientFrameType.roomAiPrompt) {
          expect(decoded.value.payload, {'text': '介绍'});
        }
        if (decoded.value.type == VoiceClientFrameType.roomSpeak) {
          expect(decoded.value.payload['mime'], 'audio/wav');
          expect(decoded.value.payload['size'], wav.length);
        }
      }
      expect(types, [
        VoiceClientFrameType.roomJoin,
        VoiceClientFrameType.roomLeave,
        VoiceClientFrameType.roomAiPrompt,
        VoiceClientFrameType.roomSpeak,
      ]);
      expect(hostFrames.last, orderedEquals(wav));
    });

    test('client-side validation refuses bad audio and prompts', () async {
      await stream.connect();
      await host();
      await waitFor(() => hostSockets.isNotEmpty);
      for (final bytes in <Uint8List>[
        Uint8List(0),
        Uint8List.fromList([1, 2, 3]),
        Uint8List(maxVoiceUtteranceBytes + 1),
      ]) {
        await expectLater(
          stream.speak(bytes),
          throwsA(isA<FormatException>()),
        );
      }
      for (final text in ['', '   ', 'a' * 201, 'line\nbreak']) {
        await expectLater(
          stream.promptAi(text),
          throwsA(isA<FormatException>()),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(hostFrames, isEmpty);
    });

    test('sending without connect is an honest state error', () async {
      await expectLater(stream.joinRoom(), throwsA(isA<StateError>()));
      await expectLater(
        stream.speak(_wav()),
        throwsA(isA<StateError>()),
      );
    });
  });
}
