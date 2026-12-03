// 群语音房页面测试：fake 状态/stream/采集/播放，全程不发声。
//
// 重点断言：收到房内语音或 AI 语音时**绝不自动调用 playAudio**，必须用户
// 点击“待播放”里的播放按钮；未接线时诚实禁用；进出房间与按住说话走注入
// 的回调；文字伴聊只在本地展示。
import 'dart:async';
import 'dart:typed_data';

import 'package:client_flutter/features/voice/voice_room_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_room_api.dart';
import 'package:client_flutter/net/voice_room_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeStream extends VoiceRoomStream {
  _FakeStream()
    : super(
        base: Uri.parse('http://127.0.0.1:1'),
        accessToken: 'fixture-token',
        conversationId: 'group-1',
      );

  final StreamController<VoiceRoomEvent> _events =
      StreamController<VoiceRoomEvent>.broadcast();
  bool connected = false;
  bool closed = false;
  int connectCalls = 0;
  final List<String> calls = <String>[];
  Uint8List? spoke;
  String? prompt;

  @override
  Stream<VoiceRoomEvent> get events => _events.stream;

  @override
  bool get isConnected => connected;

  @override
  Future<void> connect() async {
    connectCalls++;
    connected = true;
  }

  @override
  Future<void> joinRoom() async => calls.add('join');

  @override
  Future<void> leaveRoom() async => calls.add('leave');

  @override
  Future<void> speak(Uint8List wav, {String mime = 'audio/wav'}) async {
    spoke = wav;
    calls.add('speak');
  }

  @override
  Future<void> promptAi(String text) async {
    prompt = text;
    calls.add('prompt');
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_events.isClosed) await _events.close();
  }

  void emit(VoiceRoomEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

Uint8List _wav() {
  final pcm = Uint8List.fromList(List<int>.generate(320, (index) => index % 256));
  Uint8List u32(int value) => (ByteData(4)..setUint32(0, value, Endian.little))
      .buffer
      .asUint8List();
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

VoiceRoomParticipant _participant({
  String accountId = 'owner-1',
  String displayName = '群主',
}) => VoiceRoomParticipant.fromJson({
  'accountId': accountId,
  'displayName': displayName,
  'joinedAt': '2026-11-30T12:00:00.000Z',
  'muted': false,
});

VoiceRoomStatus _status({
  bool active = true,
  bool listenEnabled = false,
  List<VoiceRoomParticipant>? participants,
}) => VoiceRoomStatus.fromJson({
  'active': active,
  'mode': 'push-to-talk',
  'listenEnabled': listenEnabled,
  'participants': [
    for (final participant in participants ?? [_participant()])
      {
        'accountId': participant.accountId,
        'displayName': participant.displayName,
        'joinedAt': participant.joinedAt.toIso8601String(),
        'muted': participant.muted,
      },
  ],
});

FilledButton _joinButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byKey(const Key('voice-room-join')));

FilledButton _promptButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byKey(const Key('voice-room-prompt-send')));

Future<void> _pump(
  WidgetTester tester, {
  VoiceRoomStatus? status,
  Object? loadError,
  _FakeStream? stream,
  Future<Uint8List?> Function()? recordUtterance,
  Future<void> Function(List<int> bytes, String mime)? playAudio,
  Future<bool> Function(bool enabled)? updateListenEnabled,
  bool loadStatus = true,
  Key? screenKey,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: VoiceRoomScreen(
        key: screenKey,
        conversationId: 'group-1',
        loadStatus: loadStatus
            ? () async {
                if (loadError != null) throw loadError;
                return status ?? _status();
              }
            : null,
        stream: stream,
        recordUtterance: recordUtterance,
        playAudio: playAudio,
        updateListenEnabled: updateListenEnabled,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _join(WidgetTester tester) async {
  await _tap(tester, find.byKey(const Key('voice-room-join')));
}

/// 滚动到目标再点击（页面较长，目标可能在视口外）。
Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enter(
  WidgetTester tester,
  Finder finder,
  String text,
) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.enterText(finder, text);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('unbound inputs are honestly disabled', (tester) async {
    await _pump(tester, loadStatus: false);
    expect(find.byKey(const Key('voice-room-unbound')), findsOneWidget);
    expect(find.byKey(const Key('voice-room-status-unbound')), findsOneWidget);
    expect(_joinButton(tester).onPressed, isNull);
    expect(_promptButton(tester).onPressed, isNull);
    expect(find.textContaining('需先加入并注入采集回调'), findsOneWidget);
    // 本地文字展示不需要网络，仍然可用。
    await _enter(
      tester,
      find.byKey(const Key('voice-room-text-input')),
      '本地你好',
    );
    await _tap(tester, find.byKey(const Key('voice-room-text-send')));
    expect(find.text('本地你好'), findsOneWidget);
  });

  testWidgets('renders strict status and suspended state', (tester) async {
    await _pump(
      tester,
      status: _status(
        listenEnabled: true,
        participants: [
          _participant(),
          _participant(accountId: 'member-1', displayName: '成员'),
        ],
      ),
    );
    expect(find.byKey(const Key('voice-room-status')), findsOneWidget);
    expect(find.text('房间在线'), findsOneWidget);
    expect(find.text('AI 旁听：已开启'), findsOneWidget);
    expect(find.textContaining('群主'), findsWidgets);
    expect(find.textContaining('成员'), findsWidgets);
    expect(find.text('模式：按住说话（push-to-talk）'), findsOneWidget);

    await _pump(
      tester,
      screenKey: const ValueKey('suspended'),
      status: _status(active: false, participants: []),
    );
    expect(find.text('房间已挂起（无人在线）'), findsOneWidget);
  });

  testWidgets('status errors stay honest and bounded', (tester) async {
    await _pump(
      tester,
      loadError: const HostRequestException(
        Failure(FailureCode.notFound, 'secret-detail'),
      ),
    );
    expect(find.byKey(const Key('voice-room-status-error')), findsOneWidget);
    expect(find.textContaining('无权访问该语音房'), findsOneWidget);
    expect(find.textContaining('secret-detail'), findsNothing);
  });

  testWidgets('join and leave drive the injected stream', (tester) async {
    final stream = _FakeStream();
    await _pump(tester, stream: stream);
    expect(_joinButton(tester).onPressed, isNotNull);
    await _join(tester);
    expect(stream.connectCalls, 1);
    expect(stream.calls, contains('join'));
    expect(find.textContaining('已在房间内'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(find.byKey(const Key('voice-room-leave')))
          .onPressed,
      isNotNull,
    );
    await _tap(tester, find.byKey(const Key('voice-room-leave')));
    expect(stream.calls, contains('leave'));
  });

  testWidgets('push-to-talk records and sends injected bytes', (tester) async {
    final stream = _FakeStream();
    final wav = _wav();
    var records = 0;
    await _pump(
      tester,
      stream: stream,
      recordUtterance: () async {
        records++;
        return wav;
      },
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('voice-room-join')))
          .onPressed,
      isNotNull,
    );
    await _join(tester);
    await _tap(tester, find.byKey(const Key('voice-room-ptt')));
    expect(records, 1);
    expect(stream.spoke, isNotNull);
    expect(stream.spoke, orderedEquals(wav));
    expect(stream.calls, contains('speak'));
  });

  testWidgets('received relayed speech is queued, never auto-played',
      (tester) async {
    final stream = _FakeStream();
    final played = <(Uint8List, String)>[];
    final wav = _wav();
    await _pump(
      tester,
      stream: stream,
      playAudio: (bytes, mime) async {
        played.add((Uint8List.fromList(bytes), mime));
      },
    );
    await _join(tester);
    stream.emit(
      VoiceRoomRelayedSpeech(
        fromAccountId: 'member-1',
        seq: 3,
        mime: 'audio/wav',
        bytes: wav,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('群成员 member-1 的语音'), findsOneWidget);
    expect(played, isEmpty, reason: '不得自动播放');
    await _tap(tester, find.byKey(const Key('voice-room-play-0')));
    expect(played.length, 1);
    expect(played.single.$1, orderedEquals(wav));
    expect(played.single.$2, 'audio/wav');
  });

  testWidgets('speaking state exists only while the injected playback runs', (
    tester,
  ) async {
    final stream = _FakeStream();
    final playback = Completer<void>();
    final wav = _wav();
    await _pump(
      tester,
      stream: stream,
      playAudio: (bytes, mime) => playback.future,
    );
    await _join(tester);
    expect(find.byKey(const Key('voice-room-speaking')), findsNothing);

    stream.emit(
      VoiceRoomRelayedSpeech(
        fromAccountId: 'owner-1',
        seq: 5,
        mime: 'audio/wav',
        bytes: wav,
      ),
    );
    await tester.pumpAndSettle();
    // 收到语音只是入列，不能因此显示“正在说话”。
    expect(find.byKey(const Key('voice-room-speaking')), findsNothing);
    expect(find.textContaining('正在播放…'), findsNothing);

    await _tap(tester, find.byKey(const Key('voice-room-play-0')));
    // 真实播放调用期间才显示发言人焦点；页面没有伪造波形或循环动画。
    expect(find.byKey(const Key('voice-room-speaking')), findsOneWidget);
    expect(find.textContaining('正在说话'), findsWidgets);
    expect(find.textContaining('正在播放…'), findsOneWidget);

    playback.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('voice-room-speaking')), findsNothing);
    expect(find.textContaining('正在播放…'), findsNothing);
  });

  testWidgets('AI transcript is shown but its audio is not auto-played',
      (tester) async {
    final stream = _FakeStream();
    final played = <(Uint8List, String)>[];
    final wav = _wav();
    await _pump(
      tester,
      stream: stream,
      playAudio: (bytes, mime) async {
        played.add((Uint8List.fromList(bytes), mime));
      },
    );
    await _join(tester);
    stream.emit(
      const VoiceRoomTranscript(role: 'ai', text: '鲸鱼听见了。', seq: 2),
    );
    stream.emit(
      VoiceRoomSpeech(
        seq: 2,
        mime: 'audio/mpeg',
        durationMs: 1200,
        text: '鲸鱼听见了。',
        bytes: wav,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('AI：鲸鱼听见了。'), findsWidgets);
    expect(played, isEmpty, reason: '不得自动播放');
    await _tap(tester, find.byKey(const Key('voice-room-play-0')));
    expect(played.single.$2, 'audio/mpeg');
  });

  testWidgets('prompt sends text and waits for explicit playback',
      (tester) async {
    final stream = _FakeStream();
    final played = <(Uint8List, String)>[];
    var plays = 0;
    await _pump(
      tester,
      stream: stream,
      playAudio: (bytes, mime) async {
        plays++;
        played.add((Uint8List.fromList(bytes), mime));
      },
    );
    await _join(tester);
    await _enter(
      tester,
      find.byKey(const Key('voice-room-prompt-input')),
      '介绍一下自己',
    );
    await _tap(tester, find.byKey(const Key('voice-room-prompt-send')));
    expect(stream.prompt, '介绍一下自己');
    expect(plays, 0);
    expect(find.text('已点名 AI；语音需手动点播放。'), findsOneWidget);
    stream.emit(
      const VoiceRoomTranscript(role: 'ai', text: '我是鲸鱼。', seq: 1),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('我是鲸鱼。'), findsOneWidget);
  });

  testWidgets('failure and disconnect copy are honest', (tester) async {
    final stream = _FakeStream();
    await _pump(tester, stream: stream);
    await _join(tester);
    stream.emit(const VoiceRoomFailure('rate_limited'));
    await tester.pumpAndSettle();
    expect(find.textContaining('10 秒内只能点名一次'), findsOneWidget);
    stream.emit(const VoiceRoomFailure('model_unavailable'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不会伪造'), findsOneWidget);
    stream.emit(const VoiceRoomDisconnected());
    await tester.pumpAndSettle();
    expect(find.textContaining('不会自动重连'), findsOneWidget);
  });

  testWidgets('listen switch is only visible with an injected writer',
      (tester) async {
    await _pump(tester, status: _status(listenEnabled: false));
    expect(find.byKey(const Key('voice-room-listen-switch')), findsNothing);

    bool? written;
    final stream = _FakeStream();
    await _pump(
      tester,
      stream: stream,
      status: _status(listenEnabled: false),
      updateListenEnabled: (enabled) async {
        written = enabled;
        return enabled;
      },
    );
    await _tap(tester, find.byKey(const Key('voice-room-listen-switch')));
    expect(written, isTrue);
    expect(find.text('AI 旁听：已开启'), findsOneWidget);
  });

  testWidgets('local text companion never touches the network', (tester) async {
    final stream = _FakeStream();
    await _pump(tester, stream: stream);
    await _enter(
      tester,
      find.byKey(const Key('voice-room-text-input')),
      '只在本机显示',
    );
    await _tap(tester, find.byKey(const Key('voice-room-text-send')));
    expect(find.text('只在本机显示'), findsOneWidget);
    expect(stream.calls, isEmpty);
    expect(find.textContaining('文字伴聊由消息页承载'), findsOneWidget);
  });
}
