import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/app/runtime.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture, channel;
import 'support/voice_wav_fixture.dart';

const _chat = 'group';
const _voiceRow = 'voice-row';
const _timestamp = '2026-11-20T00:00:00.000Z';

final _wav = wavPcm(samples: 16000);

class _TranscriptionHost {
  _TranscriptionHost(this.fixture);
  final Fixture fixture;
  final runtime = ClientRuntime();
  int readCalls = 0;
  int transcribeCalls = 0;
  int readStatus = 200;
  int transcribeStatus = 200;
  bool serveM4a = false;
  Map<String, Object?>? transcriptionBody;

  static Future<_TranscriptionHost> create() async {
    final fixture = await Fixture.create();
    final host = _TranscriptionHost(fixture);
    addTearDown(() async {
      host.runtime.dispose();
      await fixture.cleanup();
    });
    fixture.secure = jsonEncode(fixture.session());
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
    await runtime.shell.markRead(_chat, runtime.shell.lastSeqFor(_chat));
    await runtime.selectConversation(_chat);
    expect(runtime.messages.single.voiceAttachment, isTrue);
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
      return _reply(request, {
        'messages': [
          {
            'conversationId': _chat,
            'seq': 1,
            'messageId': _voiceRow,
            'senderId': 'bob',
            'kind': 'audio',
            'body': {'attachmentId': 'attachment-voice', 'durationMs': 1000},
            'sentAt': _timestamp,
          },
        ],
        'hasMore': false,
      });
    }
    if (method == 'GET' && path.endsWith('/voice-attachment')) {
      readCalls++;
      if (readStatus != 200) {
        return _reply(request, {'error': 'not_found'}, readStatus);
      }
      if (serveM4a) {
        final m4a = Uint8List.fromList([
          0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x4d, 0x34, 0x41, 0x20, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
        return _reply(request, voiceEnvelope(m4a, mime: 'audio/mp4'));
      }
      return _reply(request, voiceEnvelope(_wav));
    }
    if (method == 'POST' && path == Routes.voiceTranscription) {
      transcribeCalls++;
      transcriptionBody = (jsonDecode(raw) as Map).cast<String, Object?>();
      if (transcribeStatus != 200) {
        return _reply(request, {'error': 'unavailable'}, transcribeStatus);
      }
      return _reply(request, {'text': '合成转写文本。'});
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('transcription is explicit, in-memory and maps to the row', () async {
    final host = await _TranscriptionHost.create();
    await host.open();
    expect(host.runtime.messages.single.transcript, isNull);
    expect(host.runtime.messages.single.transcriptPending, isFalse);
    expect(host.readCalls, 0);

    final text = await host.runtime.transcribeVoice(
      _voiceRow,
      viewIsCurrent: () => true,
    );
    expect(text, '合成转写文本。');
    expect(host.readCalls, 1);
    expect(host.transcribeCalls, 1);
    expect(host.transcriptionBody, {
      'mime': 'audio/wav',
      'size': _wav.length,
      'sha256': sha256.convert(_wav).toString(),
      'dataBase64': base64Encode(_wav),
    });
    final row = host.runtime.messages.single;
    expect(row.transcript, '合成转写文本。');
    expect(row.transcriptPending, isFalse);

    // The confirmed text is reused from memory; no automatic re-read.
    expect(
      await host.runtime.transcribeVoice(_voiceRow, viewIsCurrent: () => true),
      '合成转写文本。',
    );
    expect(host.readCalls, 1);
    expect(host.transcribeCalls, 1);
  });

  test('ASR failure returns null, clears pending and keeps playback', () async {
    final host = await _TranscriptionHost.create();
    await host.open();
    host.transcribeStatus = 503;
    expect(
      await host.runtime.transcribeVoice(_voiceRow, viewIsCurrent: () => true),
      isNull,
    );
    expect(host.runtime.messages.single.transcript, isNull);
    expect(host.runtime.messages.single.transcriptPending, isFalse);
    expect(host.runtime.supportsVoicePlayback, isTrue);
  });

  test('legacy M4A rows stay playable but are not sent to ASR', () async {
    final host = await _TranscriptionHost.create();
    await host.open();
    host.serveM4a = true;
    expect(
      await host.runtime.transcribeVoice(_voiceRow, viewIsCurrent: () => true),
      isNull,
    );
    expect(host.readCalls, 1);
    expect(host.transcribeCalls, 0);
  });

  test('a stale view or failed read issues no transcription request', () async {
    final host = await _TranscriptionHost.create();
    await host.open();
    expect(
      await host.runtime.transcribeVoice(_voiceRow, viewIsCurrent: () => false),
      isNull,
    );
    expect(host.readCalls, 0);
    host.readStatus = 404;
    expect(
      await host.runtime.transcribeVoice(_voiceRow, viewIsCurrent: () => true),
      isNull,
    );
    expect(host.readCalls, 1);
    expect(host.transcribeCalls, 0);
  });
}