import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture, channel;

/// A minimal, knowingly fake WAV: only the RIFF/WAVE magic and digest are
/// checked by the client DTO. It is never played: the Android player is mocked.
Uint8List speechWav() => Uint8List.fromList([
  0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, // 'RIFF' + size
  0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20, // 'WAVE' + 'fmt '
  0x10, 0x00, 0x00, 0x00,
]);

/// A minimal audio/mp4 envelope accepted by [VoiceMessageApi]: one ftyp box plus
/// padding. Also never played.
Uint8List attachmentM4a() => Uint8List.fromList([
  0x00, 0x00, 0x00, 0x10, // box size 16
  0x66, 0x74, 0x79, 0x70, // 'ftyp'
  0x4D, 0x34, 0x41, 0x20, // 'M4A '
  0x00, 0x00, 0x00, 0x00, // minor version
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
]);

Map<String, Object?> mediaJson(Uint8List bytes, String mime) => {
  'mime': mime,
  'size': bytes.length,
  'sha256': sha256.convert(bytes).toString(),
  'dataBase64': base64Encode(bytes),
};

/// The host's five-field speech envelope: media fields plus declared duration.
Map<String, Object?> speechJson(Uint8List bytes) => {
  ...mediaJson(bytes, 'audio/wav'),
  'durationMs': 3000,
};

Map<String, Object?> vendorStatusJson({required bool configured}) => {
  'provider': 'doubao',
  'ttsConfigured': configured,
  'asrConfigured': true,
  'defaultSpeakerConfigured': configured,
};

class _Fixture {
  _Fixture(this.host);

  final Fixture host;
  final runtime = _ObservedRuntime();
  final nativeCalls = <MethodCall>[];
  final aiVoiceRequests = <(String, String)>[];
  final attachmentRequests = <String>[];
  final voiceArrived = Completer<void>();
  final voiceAnswered = Completer<void>();
  Completer<void>? voiceGate;
  int aiVoiceStatus = 200;
  bool aiDisabled = false;
  bool vendorConfigured = true;
  bool vendorStatusMalformed = false;
  String? badSpeechDigest;
  int renewals = 0;
  bool _disposed = false;

  static Future<_Fixture> open({
    String platform = 'android',
    bool loadOwnAi = true,
    bool vendorConfigured = true,
    bool vendorStatusMalformed = false,
  }) async {
    final host = await Fixture.create();
    final f = _Fixture(host)
      ..vendorConfigured = vendorConfigured
      ..vendorStatusMalformed = vendorStatusMalformed;
    addTearDown(() async {
      f.dispose();
      // dispose() closes sockets and persistence writes without awaiting every
      // tail; Windows refuses to delete a directory with an open file. Give
      // those tails a moment, then treat a locked leftover temp dir as
      // best-effort cleanup rather than a test failure.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      try {
        await host.cleanup();
      } on FileSystemException {
        // A locked temp directory must not mask the test's real result.
      }
    });
    host.secure = jsonEncode(host.session());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return {
                'platform': platform,
                'voicePlaybackEpoch': 7,
                'voicePlaybackResumed': true,
              };
            case 'getDataDirectory':
              return host.root.path;
            case 'readSession':
              return host.secure;
            case 'hasPin':
              return false;
            case 'configurePin':
            case 'unlockPin':
              return true;
            case 'clearSession':
              host.secure = null;
              return null;
            case 'playVoiceMessage':
            case 'stopVoiceMessage':
              f.nativeCalls.add(call);
              return call.method == 'playVoiceMessage' ? true : null;
            default:
              return null;
          }
        });
    host.serve = f.respond;
    await f.runtime.initialize();
    f.runtime.reconnect?.cancel();
    f.runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await f.runtime.refreshConversations();
    await f.runtime.selectConversation('group');
    if (loadOwnAi) await f.runtime.loadOwnAi();
    expect(f.runtime.authenticated, isTrue);
    expect(f.runtime.online, isTrue);
    if (platform == 'android' && vendorConfigured && !vendorStatusMalformed) {
      expect(
        f.runtime.supportsAssistantVoice,
        isTrue,
        reason: 'configured Android fixture offers read-aloud',
      );
    }
    return f;
  }

  Future<void> _replyJson(
    HttpRequest request,
    Object body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Future<void> respond(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/api/v1/accounts/me/ai') {
      await request.drain<void>();
      await _replyJson(request, [
        if (!aiDisabled)
          {'accountId': 'ai-1', 'displayName': '小鲸', 'disabled': false}
        else
          {'accountId': 'ai-1', 'displayName': '小鲸', 'disabled': true},
      ]);
      return;
    }
    if (path == Routes.voiceVendorStatus) {
      await request.drain<void>();
      if (vendorStatusMalformed) {
        return _replyJson(request, {'provider': 'doubao'});
      }
      return _replyJson(
        request,
        vendorStatusJson(configured: vendorConfigured),
      );
    }
    final body = await utf8.decoder.bind(request).join();
    if (path.endsWith('/ai-voice')) {
      aiVoiceRequests.add((path, body));
      return _replySpeech(request);
    } else if (path.endsWith('/voice-attachment')) {
      attachmentRequests.add(path);
      return _replyJson(request, mediaJson(attachmentM4a(), 'audio/mp4'));
    } else if (path.endsWith('/auth/refresh')) {
      renewals++;
      return _replyJson(request, {'error': 'unauthenticated'}, status: 401);
    } else if (path == '/api/v1/conversations/group/ack') {
      return _replyJson(request, {'acknowledgedSeq': 6});
    } else if (path == Routes.conversations) {
      return _replyJson(request, {
        'conversations': [
          {'id': 'group', 'name': 'Owner chat'},
          {'id': 'other', 'name': 'Other conversation'},
        ],
      });
    } else if (path.endsWith('/group/sync')) {
      final after = int.parse(request.uri.queryParameters['afterSeq']!);
      final rows = [
        (1, 'ai-text', 'ai-1', 'text', {'text': '今天过得怎么样？'}),
        (2, 'human-text', 'member', 'text', {'text': '我挺好的'}),
        (3, 'my-own-text', 'alice', 'text', {'text': '我说的'}),
        (4, 'ai-recalled', 'ai-1', 'text', {'text': '撤回前', 'recalled': true}),
        (
          5,
          'ai-image',
          'ai-1',
          'image',
          {'attachmentId': 'img-1', 'name': 'photo.png'},
        ),
        (6, 'voice-one', 'member', 'audio', {'attachmentId': 'voice-asset'}),
        (7, 'ai-multiline', 'ai-1', 'text', {'text': '第一行\n第二行'}),
      ];
      return _replyJson(request, {
        'firstVisibleSeq': 1,
        'messages': [
          for (final (seq, id, sender, kind, messageBody) in rows)
            if (seq > after)
              {
                'conversationId': 'group',
                'seq': seq,
                'messageId': id,
                'senderId': sender,
                'kind': kind,
                'body': messageBody,
                'sentAt': '2026-11-20T00:00:00.000Z',
              },
        ],
        'hasMore': false,
      });
    }
    return _replyJson(request, {
      'conversations': [],
      'messages': [],
      'hasMore': false,
    });
  }

  Future<void> _replySpeech(HttpRequest request) async {
    if (!voiceArrived.isCompleted) voiceArrived.complete();
    await voiceGate?.future;
    try {
      if (aiVoiceStatus != 200) {
        final wire = switch (aiVoiceStatus) {
          400 => 'invalid_argument',
          401 => 'unauthenticated',
          403 => 'forbidden',
          404 => 'not_found',
          429 => 'model_unavailable',
          503 => 'model_unavailable',
          _ => 'internal',
        };
        await _replyJson(request, {'error': wire}, status: aiVoiceStatus);
      } else {
        final response = speechJson(speechWav());
        if (badSpeechDigest != null) response['sha256'] = badSpeechDigest!;
        await _replyJson(request, response);
      }
    } on HttpException {
      // A stop/lock can cancel the bounded read before the fixture replies.
    } on SocketException {
      // Same as above.
    } finally {
      if (!voiceAnswered.isCompleted) voiceAnswered.complete();
    }
  }

  ShellMessage message(String id) =>
      runtime.messages.singleWhere((message) => message.id == id);

  Future<void> playAssistant([String id = 'ai-text']) =>
      runtime.playAssistantVoice(id, viewIsCurrent: () => true);

  Future<void> playAttachment([String id = 'voice-one']) =>
      runtime.playVoiceMessage(id, viewIsCurrent: () => true);

  List<String> get methods => nativeCalls.map((call) => call.method).toList();

  Map<Object?, Object?> get lastNativeArgs =>
      nativeCalls.last.arguments as Map<Object?, Object?>;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    runtime.dispose();
    if (voiceGate case final gate? when !gate.isCompleted) gate.complete();
  }
}

class _ObservedRuntime extends ClientRuntime {
  Future<void>? lastAssistantPlay;

  @override
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) => lastAssistantPlay = super.playAssistantVoice(
    messageId,
    viewIsCurrent: viewIsCurrent,
    waitForView: waitForView,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'canonical messages carry the own-AI sender flag only where earned',
    () async {
      final f = await _Fixture.open();
      final ai = f.message('ai-text');
      expect(ai.senderOwnedAi, isTrue);
      expect(ai.assistantVoiceEligible, isTrue);
      expect(ai.copyText, '今天过得怎么样？');
      expect(f.message('human-text').senderOwnedAi, isFalse);
      expect(f.message('human-text').assistantVoiceEligible, isFalse);
      expect(f.message('my-own-text').senderOwnedAi, isFalse);
      expect(f.message('my-own-text').assistantVoiceEligible, isFalse);
      expect(f.message('ai-recalled').senderOwnedAi, isTrue);
      expect(f.message('ai-recalled').assistantVoiceEligible, isFalse);
      expect(f.message('ai-image').senderOwnedAi, isTrue);
      expect(f.message('ai-image').assistantVoiceEligible, isFalse);
      expect(f.message('voice-one').senderOwnedAi, isFalse);
      // Multi-line plain text is normalized to one line before synthesis.
      expect(f.message('ai-multiline').assistantVoiceEligible, isTrue);
      expect(f.message('ai-multiline').assistantVoiceText, '第一行 第二行');
    },
  );

  test('message text normalization never silently truncates for synthesis', () {
    expect(
      normalizeAssistantVoiceText('长' * 501),
      isNull,
      reason: 'over-long messages are not offered, not truncated',
    );
    expect(normalizeAssistantVoiceText('第一行\n第二行'), '第一行 第二行');
    expect(normalizeAssistantVoiceText('   '), isNull);
    expect(normalizeAssistantVoiceText(null), isNull);
  });

  test(
    'without a loaded ownership list no message is read-aloud eligible',
    () async {
      final f = await _Fixture.open(loadOwnAi: false);
      expect(f.message('ai-text').senderOwnedAi, isFalse);
      await f.playAssistant();
      expect(f.aiVoiceRequests, isEmpty);
      expect(f.nativeCalls, isEmpty);
    },
  );

  test(
    'one explicit reading posts the exact text then starts one player',
    () async {
      final f = await _Fixture.open();
      await f.playAssistant();
      expect(f.aiVoiceRequests, [
        (
          '/api/v1/conversations/group/ai-voice',
          jsonEncode({'text': '今天过得怎么样？'}),
        ),
      ]);
      expect(f.attachmentRequests, isEmpty);
      expect(f.methods, ['playVoiceMessage']);
      final args = f.lastNativeArgs;
      expect(args.keys, unorderedEquals(['requestId', 'epoch', 'bytes']));
      expect(args['epoch'], 7);
      expect(args['bytes'], orderedEquals(speechWav()));
      expect(f.runtime.assistantVoicePlayback?.phase, ShellVoicePhase.playing);
      expect(f.runtime.assistantVoicePlayback?.messageId, 'ai-text');
      expect(f.runtime.voicePlayback, isNull);

      f.runtime.stopAssistantVoice();
      expect(f.runtime.assistantVoicePlayback, isNull);
      expect(f.methods, ['playVoiceMessage', 'stopVoiceMessage']);
      expect(f.lastNativeArgs, {'requestId': args['requestId']});
    },
  );

  test('multi-line message text is sent as one normalized line', () async {
    final f = await _Fixture.open();
    await f.playAssistant('ai-multiline');
    expect(f.aiVoiceRequests, hasLength(1));
    expect(jsonDecode(f.aiVoiceRequests.single.$2), {'text': '第一行 第二行'});
    expect(f.runtime.assistantVoicePlayback?.phase, ShellVoicePhase.playing);
  });

  test(
    'an unconfigured voice vendor hides and refuses reading honestly',
    () async {
      final f = await _Fixture.open(vendorConfigured: false);
      expect(f.runtime.supportsAssistantVoice, isFalse);
      expect(f.runtime.assistantVoiceNotice, '本机语音合成未配置，朗读暂不可用；可继续用文字聊天。');
      await f.playAssistant();
      expect(f.aiVoiceRequests, isEmpty);
      expect(f.nativeCalls, isEmpty);
    },
  );

  test(
    'an unreadable vendor status leaves reading hidden but not claimed off',
    () async {
      final f = await _Fixture.open(vendorStatusMalformed: true);
      expect(f.runtime.supportsAssistantVoice, isFalse);
      expect(f.runtime.assistantVoiceNotice, isNull);
      await f.playAssistant();
      expect(f.aiVoiceRequests, isEmpty);
      expect(f.nativeCalls, isEmpty);
    },
  );

  test('ineligible rows never reach the host', () async {
    final f = await _Fixture.open();
    for (final id in [
      'human-text',
      'my-own-text',
      'ai-recalled',
      'ai-image',
      'voice-one',
      'unknown',
    ]) {
      await f.playAssistant(id);
    }
    expect(f.aiVoiceRequests, isEmpty);
    expect(f.nativeCalls, isEmpty);
  });

  test(
    'the single playback slot refuses a second start in either direction',
    () async {
      final f = await _Fixture.open();
      await f.playAttachment();
      expect(f.runtime.voicePlayback?.phase, ShellVoicePhase.playing);
      expect(f.attachmentRequests, hasLength(1));
      await f.playAssistant();
      expect(
        f.aiVoiceRequests,
        isEmpty,
        reason: 'an audio attachment is already playing',
      );
      expect(f.methods, ['playVoiceMessage']);

      f.runtime.stopVoicePlayback();
      await f.playAssistant();
      expect(f.runtime.assistantVoicePlayback?.phase, ShellVoicePhase.playing);
      await f.playAttachment();
      expect(
        f.attachmentRequests,
        hasLength(1),
        reason: 'a read-aloud attempt is already playing',
      );
      expect(f.methods, [
        'playVoiceMessage',
        'stopVoiceMessage',
        'playVoiceMessage',
      ]);
    },
  );

  test(
    'a denied or damaged host response never reaches the native player',
    () async {
      for (final (configure, phase)
          in <(void Function(_Fixture), ShellVoicePhase)>[
            (
              (f) {
                f.aiVoiceStatus = 401;
              },
              ShellVoicePhase.denied,
            ),
            (
              (f) {
                f.aiVoiceStatus = 403;
              },
              ShellVoicePhase.denied,
            ),
            (
              (f) {
                f.aiVoiceStatus = 404;
              },
              ShellVoicePhase.denied,
            ),
            (
              (f) {
                f.aiVoiceStatus = 503;
              },
              ShellVoicePhase.unavailable,
            ),
            (
              (f) {
                f.badSpeechDigest = '0' * 64;
              },
              ShellVoicePhase.unavailable,
            ),
          ]) {
        final f = await _Fixture.open();
        configure(f);
        await f.playAssistant();
        expect(f.runtime.assistantVoicePlayback?.phase, phase);
        expect(f.nativeCalls, isEmpty);
        expect(
          f.renewals,
          0,
          reason: 'a paid synthesis POST is never authentication-replayed',
        );
      }
    },
  );

  test('stopping a pending read finishes without a native command', () async {
    final f = await _Fixture.open();
    f.voiceGate = Completer<void>();
    final pending = f.playAssistant();
    await f.voiceArrived.future.timeout(const Duration(seconds: 5));
    expect(f.runtime.assistantVoicePlayback?.phase, ShellVoicePhase.loading);
    f.runtime.stopAssistantVoice();
    await pending.timeout(const Duration(seconds: 5));
    if (!f.voiceGate!.isCompleted) f.voiceGate!.complete();
    await f.voiceAnswered.future.timeout(const Duration(seconds: 5));
    expect(f.runtime.assistantVoicePlayback, isNull);
    expect(f.nativeCalls, isEmpty);
    expect(f.aiVoiceRequests, hasLength(1));
  });

  test(
    'switching conversations invalidates and stops a pending read',
    () async {
      final f = await _Fixture.open();
      f.voiceGate = Completer<void>();
      final pending = f.playAssistant();
      await f.voiceArrived.future.timeout(const Duration(seconds: 5));
      await f.runtime.selectConversation('other');
      await pending.timeout(const Duration(seconds: 5));
      if (!f.voiceGate!.isCompleted) f.voiceGate!.complete();
      await f.voiceAnswered.future.timeout(const Duration(seconds: 5));
      expect(f.runtime.assistantVoicePlayback, isNull);
      expect(f.nativeCalls, isEmpty);
    },
  );

  test('a disabled own AI loses eligibility and start permission', () async {
    final f = await _Fixture.open();
    expect(f.message('ai-text').assistantVoiceEligible, isTrue);
    f.aiDisabled = true;
    await f.runtime.loadOwnAi();
    expect(f.message('ai-text').senderOwnedAi, isFalse);
    expect(f.message('ai-text').assistantVoiceEligible, isFalse);
    await f.playAssistant();
    expect(f.aiVoiceRequests, isEmpty);
    expect(f.nativeCalls, isEmpty);
  });

  test('non-Android platforms stay honestly unsupported', () async {
    final f = await _Fixture.open(platform: 'windows');
    expect(f.runtime.supportsVoicePlayback, isFalse);
    expect(f.runtime.supportsAssistantVoice, isFalse);
    expect(f.runtime.assistantVoiceNotice, isNull);
    await f.playAssistant();
    expect(f.aiVoiceRequests, isEmpty);
    expect(f.nativeCalls, isEmpty);
  });
}
