import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture, channel;

const _chat = 'group';
const _peerFlash = 'flash-peer';
const _ownFlash = 'flash-own';
const _textMessage = 'text-one';
const _timestamp = '2026-11-20T00:00:00.000Z';

/// Synthetic image bytes; the runtime never decodes or persists them.
final _photoBytes = Uint8List.fromList(utf8.encode('flash-fixture-bytes'));

Map<String, Object?> _envelope(Uint8List bytes, {int expiresInMs = 5000}) => {
  'mime': 'image/png',
  'size': bytes.length,
  'sha256': sha256.convert(bytes).toString(),
  'dataBase64': base64Encode(bytes),
  'expiresInMs': expiresInMs,
};

class _FlashHost {
  _FlashHost(this.fixture);
  final Fixture fixture;
  final runtime = ClientRuntime();
  final requests = <(String method, String path, String body)>[];
  final uploads = <Map<String, Object?>>[];
  final chunks = <List<int>>[];
  final consumed = <String>[];
  final deletedAttachments = <String>[];
  int openCalls = 0;
  int messagePosts = 0;
  int openStatus = 200;
  bool consumeConfirmed = true;
  Map<String, Object?>? submitted;
  Completer<void>? gate;
  late File picked;

  static Future<_FlashHost> create() async {
    final fixture = await Fixture.create();
    final host = _FlashHost(fixture);
    addTearDown(() async {
      host.runtime.dispose();
      await fixture.cleanup();
    });
    fixture.secure = jsonEncode(fixture.session());
    host.picked = File('${fixture.root.path}/picked-flash.png');
    await host.picked.writeAsBytes(_photoBytes);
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
            case 'configurePin':
            case 'unlockPin':
              return true;
            case 'storeSession':
              fixture.secure =
                  (call.arguments as Map<Object?, Object?>)['json'] as String;
              return null;
            case 'clearSession':
              fixture.secure = null;
              return null;
            case 'pickAttachment':
              return <String, Object?>{
                'path': host.picked.path,
                'name': 'picked-flash.png',
                'mime': 'image/png',
                'temporary': true,
              };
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
    // Start in an already-read chat so the runtime's background read
    // checkpoint cannot race fixture deletion on Windows at teardown.
    await runtime.shell.markRead(_chat, runtime.shell.lastSeqFor(_chat));
    await runtime.selectConversation(_chat);
  }

  Future<void> serve(HttpRequest request) async {
    final raw = await utf8.decoder.bind(request).join();
    final method = request.method;
    final path = request.uri.path;
    requests.add((method, path, raw));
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
            'messageId': _peerFlash,
            'senderId': 'bob',
            'kind': 'flash',
            'body': {'attachmentId': 'attachment-peer'},
            'sentAt': _timestamp,
          },
          {
            'conversationId': _chat,
            'seq': 2,
            'messageId': _textMessage,
            'senderId': 'bob',
            'kind': 'text',
            'body': {'text': '普通消息'},
            'sentAt': _timestamp,
          },
          {
            'conversationId': _chat,
            'seq': 3,
            'messageId': _ownFlash,
            'senderId': 'alice',
            'kind': 'flash',
            'body': {'attachmentId': 'attachment-own'},
            'sentAt': _timestamp,
          },
        ],
        'hasMore': false,
      });
    }
    if (method == 'POST' &&
        path == '/api/v1/conversations/$_chat/messages/$_peerFlash/flash') {
      openCalls++;
      final pending = gate;
      if (pending != null) await pending.future;
      if (openStatus != 200) {
        return _reply(request, {'error': 'hidden'}, openStatus);
      }
      return _reply(request, _envelope(_photoBytes));
    }
    if (method == 'POST' &&
        path ==
            '/api/v1/conversations/$_chat/messages/$_peerFlash/flash/consume') {
      if (!consumeConfirmed) {
        return _reply(request, {'error': 'conflict'}, 409);
      }
      consumed.add(_peerFlash);
      return _reply(request, {'consumed': true});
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
        'id': 'attachment-1',
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
        'extractionStatus': 'unsupported',
      });
    }
    if (method == 'DELETE' &&
        path == Routes.attachment.replaceAll('{attachmentId}', 'attachment-1')) {
      deletedAttachments.add('attachment-1');
      return _reply(request, {'removed': true});
    }
    if (method == 'POST' && path == '/api/v1/conversations/$_chat/messages') {
      messagePosts++;
      submitted = (jsonDecode(raw) as Map).cast<String, Object?>();
      return _reply(request, {
        'duplicate': false,
        'message': {
          'conversationId': _chat,
          'messageId': 'server-message',
          'seq': 4,
          'senderId': 'alice',
          'kind': submitted!['kind'],
          'body': submitted!['body'],
          'sentAt': _timestamp,
        },
      });
    }
    if (method == 'POST' && path.endsWith('/ack')) {
      return _reply(request, {'acknowledgedSeq': 3});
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

Future<void> _nativeLock() async {
  const codec = StandardMethodCodec();
  final done = Completer<void>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('event', {'type': 'lock'})),
        (_) => done.complete(),
      );
  await done.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('flash rows are placeholders without operations and fetch no bytes', () async {
    final host = await _FlashHost.create();
    await host.open();
    final rows = {for (final row in host.runtime.messages) row.id: row};
    final peer = rows[_peerFlash]!;
    expect(peer.viewOnce, isTrue);
    expect(peer.viewOnceOpenedLocal, isFalse);
    expect(peer.text, '闪照 · 点击查看一次');
    expect(peer.favoriteEligible, isFalse);
    expect(peer.operationEligible, isFalse);
    expect(peer.imageAttachment, isFalse);
    expect(peer.attachmentId, 'attachment-peer');
    final own = rows[_ownFlash]!;
    expect(own.outgoing, isTrue);
    expect(own.text, '闪照已发送');
    expect(host.openCalls, 0);
  });

  test('explicit open fetches once; consume burns locally and hides reopen', () async {
    final host = await _FlashHost.create();
    await host.open();
    final photo = await host.runtime.openFlashPhoto(_peerFlash);
    expect(photo, isNotNull);
    expect(photo!.bytes, orderedEquals(_photoBytes));
    expect(photo.mime, 'image/png');
    expect(photo.expiresInMs, 5000);
    expect(host.openCalls, 1);
    expect(
      host.requests.where((r) => r.$1 == 'POST' && r.$2.endsWith('/flash')),
      hasLength(1),
    );
    await host.runtime.consumeFlashPhoto(_peerFlash);
    expect(host.consumed, [_peerFlash]);
    final row = host.runtime.messages.firstWhere((m) => m.id == _peerFlash);
    expect(row.viewOnceOpenedLocal, isTrue);
    expect(row.text, '闪照已销毁');
    expect(await host.runtime.openFlashPhoto(_peerFlash), isNull);
    expect(host.openCalls, 1);
  });

  test('sender and non-flash rows never open', () async {
    final host = await _FlashHost.create();
    await host.open();
    expect(await host.runtime.openFlashPhoto(_ownFlash), isNull);
    expect(await host.runtime.openFlashPhoto(_textMessage), isNull);
    expect(await host.runtime.openFlashPhoto('unknown'), isNull);
    expect(host.openCalls, 0);
  });

  test('a lock while the open request is in flight discards the bytes', () async {
    final host = await _FlashHost.create();
    await host.open();
    host.gate = Completer<void>();
    final pending = host.runtime.openFlashPhoto(_peerFlash);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await host.runtime.setAppLock(true, '1234');
    await _nativeLock();
    host.gate!.complete();
    expect(await pending, isNull);
    expect(host.openCalls, 1);
  });

  test('a refused open returns null and leaves the row intact', () async {
    final host = await _FlashHost.create();
    await host.open();
    host.openStatus = 404;
    expect(await host.runtime.openFlashPhoto(_peerFlash), isNull);
    expect(host.openCalls, 1);
    expect(
      host.runtime.messages.firstWhere((m) => m.id == _peerFlash).viewOnceOpenedLocal,
      isFalse,
    );
  });

  test('consume failure still hides the local row', () async {
    final host = await _FlashHost.create();
    await host.open();
    host.consumeConfirmed = false;
    await host.runtime.consumeFlashPhoto(_peerFlash);
    expect(host.consumed, isEmpty);
    expect(
      host.runtime.messages.firstWhere((m) => m.id == _peerFlash).viewOnceOpenedLocal,
      isTrue,
    );
  });

  test('send uploads one image and submits a flash message', () async {
    final host = await _FlashHost.create();
    await host.open();
    await host.runtime.sendFlashPhoto();
    expect(host.runtime.error, isNull);
    expect(host.uploads.single, {
      'mime': 'image/png',
      'size': _photoBytes.length,
      'kind': 'image',
      'conversationId': _chat,
    });
    expect(host.chunks.expand((chunk) => chunk), orderedEquals(_photoBytes));
    expect(host.submitted, {
      'clientMsgId': isA<String>(),
      'kind': 'flash',
      'body': {'attachmentId': 'attachment-1'},
    });
    expect(host.messagePosts, 1);
    expect(host.runtime.queuedCount, 0);
    expect(
      host.requests.map((r) => r.$3).join('\n'),
      isNot(contains(host.picked.path)),
    );
  });
}