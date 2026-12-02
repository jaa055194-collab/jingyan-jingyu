import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture, channel;
import 'support/voice_wav_fixture.dart';
import 'ui_test.dart' show TestShellModel;

const _chat = 'group';
const _timestamp = '2026-11-20T00:00:00.000Z';

class _VoiceHost {
  _VoiceHost(this.fixture);
  final Fixture fixture;
  final runtime = ClientRuntime();
  final uploads = <Map<String, Object?>>[];
  final chunks = <List<int>>[];
  int startCalls = 0;
  int cancelCalls = 0;
  int messagePosts = 0;
  bool started = true;
  Uint8List? clipBytes;
  int clipDurationMs = 1000;
  Map<String, Object?>? submitted;

  static Future<_VoiceHost> create() async {
    final fixture = await Fixture.create();
    final host = _VoiceHost(fixture);
    addTearDown(() async {
      host.runtime.dispose();
      await fixture.cleanup();
    });
    fixture.secure = jsonEncode(fixture.session());
    host.clipBytes = wavPcm(samples: 16000);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return <String, Object?>{
                'platform': 'android',
                'voicePlaybackEpoch': 1,
              };
            case 'getDataDirectory':
              return fixture.root.path;
            case 'readSession':
              return fixture.secure;
            case 'hasPin':
              return false;
            case 'storeSession':
              fixture.secure =
                  (call.arguments as Map<Object?, Object?>)['json'] as String;
              return null;
            case 'clearSession':
              fixture.secure = null;
              return null;
            case 'startVoiceRecording':
              host.startCalls++;
              return host.started;
            case 'stopVoiceRecording':
              final bytes = host.clipBytes;
              if (bytes == null) return null;
              return <String, Object?>{
                'bytes': bytes,
                'durationMs': host.clipDurationMs,
                'sampleRate': 16000,
              };
            case 'cancelVoiceRecording':
              host.cancelCalls++;
              return null;
            default:
              return null;
          }
        });
    fixture.serve = host.serve;
    return host;
  }

  Future<void> open() async {
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    await runtime.shell.markRead(_chat, runtime.shell.lastSeqFor(_chat));
    await runtime.selectConversation(_chat);
  }

  Future<void> serve(HttpRequest request) async {
    final raw = await utf8.decoder.bind(request).join();
    final method = request.method;
    final path = request.uri.path;
    if (method == 'GET' && path == Routes.hostInfo) {
      return _reply(request, {'error': 'forbidden'}, 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return _reply(request, {
        'conversations': [
          {'id': _chat, 'name': 'Group', 'ownerAccountId': 'alice'},
        ],
      });
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return _reply(request, {'conversations': []});
    }
    if (method == 'GET' && path.endsWith('/sync')) {
      return _reply(request, {'messages': [], 'hasMore': false});
    }
    if (method == 'POST' && path == Routes.attachmentUploads) {
      uploads.add((jsonDecode(raw) as Map).cast<String, Object?>());
      return _reply(request, {'uploadId': 'upload-1', 'chunkSize': 512 * 1024});
    }
    if (method == 'PUT' && path.contains('/attachments/uploads/upload-1/chunks/')) {
      final index = int.parse(request.uri.pathSegments.last);
      chunks.add(base64Decode((jsonDecode(raw) as Map)['dataBase64'] as String));
      final total = chunks.fold<int>(0, (sum, chunk) => sum + chunk.length);
      return _reply(request, {'received': total, 'nextChunk': index + 1});
    }
    if (method == 'POST' && path.endsWith('/complete')) {
      final bytes = chunks.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      return _reply(request, {
        'id': 'attachment-voice',
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
        'extractionStatus': 'unsupported',
      });
    }
    if (method == 'POST' && path == '/api/v1/conversations/$_chat/messages') {
      messagePosts++;
      submitted = (jsonDecode(raw) as Map).cast<String, Object?>();
      return _reply(request, {
        'duplicate': false,
        'message': {
          'conversationId': _chat,
          'messageId': 'server-voice',
          'seq': 1,
          'senderId': 'alice',
          'kind': submitted!['kind'],
          'body': submitted!['body'],
          'sentAt': _timestamp,
        },
      });
    }
    if (method == 'POST' && path.endsWith('/ack')) {
      return _reply(request, {'acknowledgedSeq': 1});
    }
    return _reply(request, {'error': 'not_found'}, 404);
  }

  Future<void> _reply(
    HttpRequest request,
    Map<String, Object?> body, [
    int status = 200,
  ]) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}

class _RecorderModel extends TestShellModel {
  _RecorderModel() {
    connectedAccountId = 'reader';
    online = true;
    selectedConversationId = 'a';
    messages = const [];
  }

  @override
  bool supportsVoiceRecording = true;
  @override
  bool voiceRecording = false;
  int starts = 0;
  int stops = 0;
  int cancels = 0;

  @override
  Future<void> startVoiceRecording() async {
    starts++;
    voiceRecording = true;
    notifyListeners();
  }

  @override
  Future<void> stopVoiceRecording() async {
    stops++;
    voiceRecording = false;
    notifyListeners();
  }

  @override
  Future<void> cancelVoiceRecording() async {
    cancels++;
    voiceRecording = false;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('NativePlatform voice recording', () {
    final platform = NativePlatform();

    void mock(Future<Object?> Function(MethodCall call) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativePlatform.channel, handler);
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativePlatform.channel, null);
    });

    test('a valid WAV clip is parsed and verified', () async {
      final bytes = wavPcm(samples: 16000);
      mock((call) async {
        switch (call.method) {
          case 'startVoiceRecording':
            return true;
          case 'stopVoiceRecording':
            return <String, Object?>{
              'bytes': bytes,
              'durationMs': 1000,
              'sampleRate': 16000,
            };
          case 'cancelVoiceRecording':
            return null;
          default:
            return null;
        }
      });
      expect(await platform.startVoiceRecording(), isTrue);
      final clip = await platform.stopVoiceRecording();
      expect(clip, isNotNull);
      expect(clip!.bytes, orderedEquals(bytes));
      expect(clip.durationMs, 1000);
      expect(clip.sampleRate, 16000);
      await platform.cancelVoiceRecording();
    });

    test('denied or cancelled recordings return no media', () async {
      mock((call) async => call.method == 'startVoiceRecording' ? false : null);
      expect(await platform.startVoiceRecording(), isFalse);
      expect(await platform.stopVoiceRecording(), isNull);
    });

    test('malformed platform clips are rejected instead of uploaded', () async {
      final valid = wavPcm(samples: 16000);
      final badHeader = Uint8List.fromList(valid)..setAll(0, 'JUNK'.codeUnits);
      final truncated = Uint8List.sublistView(valid, 0, 30);
      final oddPcm = Uint8List.fromList([...valid, 7]);
      for (final raw in <Object?>[
        {'bytes': badHeader, 'durationMs': 1000, 'sampleRate': 16000},
        {'bytes': truncated, 'durationMs': 1000, 'sampleRate': 16000},
        {'bytes': valid, 'durationMs': 1001, 'sampleRate': 16000},
        {'bytes': valid, 'durationMs': 1000, 'sampleRate': 8000},
        {'bytes': valid, 'durationMs': 0, 'sampleRate': 16000},
        {'bytes': valid, 'durationMs': 1000, 'sampleRate': 16000, 'path': '/x'},
        {'bytes': oddPcm, 'durationMs': 1000, 'sampleRate': 16000},
      ]) {
        mock((call) async => raw);
        await expectLater(
          platform.stopVoiceRecording(),
          throwsFormatException,
          reason: 'reject malformed ${raw.runtimeType}',
        );
      }
    });

    test('platform channel errors become FormatExceptions', () async {
      mock((call) async => throw PlatformException(code: 'mic_busy'));
      await expectLater(
        platform.startVoiceRecording(),
        throwsFormatException,
      );
      await expectLater(
        platform.stopVoiceRecording(),
        throwsFormatException,
      );
    });
  });

  group('runtime recording flow', () {
    test('records, uploads the WAV and sends one audio message', () async {
      final host = await _VoiceHost.create();
      await host.open();
      expect(host.runtime.supportsVoiceRecording, isTrue);
      expect(host.runtime.voiceRecording, isFalse);

      await host.runtime.startVoiceRecording();
      expect(host.runtime.voiceRecording, isTrue);
      expect(host.startCalls, 1);

      await host.runtime.stopVoiceRecording();
      expect(host.runtime.voiceRecording, isFalse);
      expect(host.runtime.error, isNull);
      final clip = host.clipBytes!;
      expect(host.uploads.single, {
        'mime': 'audio/wav',
        'size': clip.length,
        'kind': 'voice',
        'conversationId': _chat,
      });
      expect(host.chunks.expand((chunk) => chunk), orderedEquals(clip));
      expect(host.submitted, {
        'clientMsgId': isA<String>(),
        'kind': 'audio',
        'body': {'attachmentId': 'attachment-voice', 'durationMs': 1000},
      });
      expect(host.messagePosts, 1);
      expect(host.runtime.queuedCount, 0);
    });

    test('cancelling releases the microphone and uploads nothing', () async {
      final host = await _VoiceHost.create();
      await host.open();
      await host.runtime.startVoiceRecording();
      await host.runtime.cancelVoiceRecording();
      expect(host.runtime.voiceRecording, isFalse);
      expect(host.cancelCalls, 1);
      expect(host.uploads, isEmpty);
      expect(host.messagePosts, 0);
    });

    test('denied permission is reported honestly and records nothing', () async {
      final host = await _VoiceHost.create();
      await host.open();
      host.started = false;
      await host.runtime.startVoiceRecording();
      expect(host.runtime.voiceRecording, isFalse);
      expect(host.runtime.error, contains('未授予录音权限'));
      expect(host.uploads, isEmpty);
    });

    test('an empty clip is reported without uploading', () async {
      final host = await _VoiceHost.create();
      await host.open();
      await host.runtime.startVoiceRecording();
      host.clipBytes = null;
      await host.runtime.stopVoiceRecording();
      expect(host.runtime.voiceRecording, isFalse);
      expect(host.runtime.error, contains('没有录到语音'));
      expect(host.uploads, isEmpty);
      expect(host.messagePosts, 0);
    });
  });

  group('composer recorder UI', () {
    Future<void> pumpChat(WidgetTester tester, _RecorderModel model) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: model,
            builder: (_, _) => Scaffold(body: ChatPane(model: model)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('tap starts, stop finishes and cancel discards', (tester) async {
      final model = _RecorderModel();
      await pumpChat(tester, model);
      expect(find.byKey(const Key('record-voice')), findsOneWidget);
      expect(find.byKey(const Key('record-voice-start')), findsOneWidget);
      expect(find.byKey(const Key('record-voice-stop')), findsNothing);

      await tester.tap(find.byKey(const Key('record-voice-start')));
      await tester.pumpAndSettle();
      expect(model.starts, 1);
      expect(find.byKey(const Key('record-voice-timer')), findsOneWidget);
      expect(find.byKey(const Key('record-voice-stop')), findsOneWidget);
      expect(find.byKey(const Key('record-voice-cancel')), findsOneWidget);

      await tester.tap(find.byKey(const Key('record-voice-stop')));
      await tester.pumpAndSettle();
      expect(model.stops, 1);
      expect(find.byKey(const Key('record-voice-start')), findsOneWidget);

      await tester.tap(find.byKey(const Key('record-voice-start')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('record-voice-cancel')));
      await tester.pumpAndSettle();
      expect(model.cancels, 1);
      expect(model.voiceRecording, isFalse);
    });

    testWidgets('recording auto-stops at the 60 s cap', (tester) async {
      final model = _RecorderModel();
      await pumpChat(tester, model);
      await tester.tap(find.byKey(const Key('record-voice-start')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 61));
      await tester.pumpAndSettle();
      expect(model.stops, 1);
      expect(model.starts, 1);
      expect(find.byKey(const Key('record-voice-start')), findsOneWidget);
    });
  });
}