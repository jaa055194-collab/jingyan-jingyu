import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/data/vault_blob_store.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

/// Wraps the runtime's persistence and runs [onHandoff] exactly when the
/// pending-attachment queue is checkpointed as empty, which is the moment the
/// outbox has already taken the row and the pending row is not retired yet.
class _PendingHandoffPersistence implements ClientPersistence {
  _PendingHandoffPersistence(this.delegate, this.onHandoff);

  final ClientPersistence delegate;
  final void Function() onHandoff;

  @override
  Future<Map<String, Object?>?> read() => delegate.read();

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    final section = snapshot['pendingAttachments'];
    if (section is Map && (section['items'] as List?)?.isEmpty == true) {
      onHandoff();
    }
    await delegate.write(snapshot);
  }
}

class _MemoryVault implements VaultRecordStore {
  final records = <String, Map<String, Object?>>{};

  @override
  Future<Map<String, Object?>?> readRecord(String scope) async =>
      records[scope] == null
      ? null
      : Map<String, Object?>.from(records[scope]!);

  @override
  Future<void> writeRecord(String scope, Map<String, Object?> record) async =>
      records[scope] = Map<String, Object?>.from(record);

  @override
  Future<void> removeRecord(String scope) async => records.remove(scope);
}

const _group = 'offline-image-group';
const _imageBytes = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

/// Synthetic host that can be switched offline without stopping its listener.
/// It implements the existing attachment upload stages and message submission.
class _Host {
  _Host(this.fixture);
  final Fixture fixture;
  bool online = true;
  final uploads = <Map<String, Object?>>[];
  final chunks = <int>[];
  int messagePosts = 0;
  final submitted = <String, Object?>{};
  File? _picked;
  String _pickedName = '';
  bool _pickedTemporary = false;

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<ClientRuntime> open({ClientRuntime? runtime}) async {
    final opened = runtime ?? ClientRuntime();
    addTearDown(opened.dispose);
    await opened.initialize();
    opened.reconnect?.cancel();
    await opened.refreshConversations();
    expect(opened.authenticated, isTrue);
    return opened;
  }

  /// Writes a synthetic image and points the existing native picker channel at
  /// it. The picker copy is marked temporary, so the shell must delete it.
  Future<File> usePicker(String name) async {
    final file = File('${fixture.root.path}/$name');
    await file.writeAsBytes(_imageBytes);
    _picked = file;
    _pickedName = name;
    _pickedTemporary = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      if (call.method == 'pickAttachment') {
        final picked = _picked;
        if (picked == null) return null;
        return {
          'path': picked.path,
          'name': _pickedName,
          'temporary': _pickedTemporary,
        };
      }
      return switch (call.method) {
        'initialize' => <String, Object?>{},
        'getDataDirectory' => fixture.root.path,
        'readSession' => fixture.secure,
        'storeSession' => null,
        'hasPin' => false,
        'clearSession' => null,
        _ => null,
      };
    });
    return file;
  }

  Future<void> serve(HttpRequest request) async {
    final body = request.method == 'POST' || request.method == 'PUT'
        ? await utf8.decoder.bind(request).join()
        : '';
    if (!online) {
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    final path = request.uri.path;
    if (request.method == 'GET') {
      if (path == Routes.hostInfo) {
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      }
      if (path == Routes.conversations) {
        return fixture.reply(request, {
          'conversations': [
            {'id': _group, 'name': 'Group', 'ownerAccountId': 'alice'},
          ],
        });
      }
      if (path == Routes.directConversations) {
        return fixture.reply(request, {'conversations': []});
      }
      if (path == '/api/v1/conversations/$_group/sync') {
        return fixture.reply(request, {
          'messages': messagePosts == 0
              ? []
              : [
                  {
                    'conversationId': _group,
                    'messageId': 'server-message',
                    'seq': 1,
                    'senderId': 'alice',
                    'kind': submitted['kind'],
                    'body': submitted['body'],
                    'sentAt': '2026-11-29T00:00:00Z',
                  },
                ],
          'hasMore': false,
        });
      }
    }
    if (request.method == 'POST' && path == Routes.attachmentUploads) {
      uploads.add((jsonDecode(body) as Map).cast<String, Object?>());
      return fixture.reply(request, {'uploadId': 'upload-1', 'chunkSize': 4});
    }
    if (request.method == 'PUT' && path.contains('/uploads/upload-1/chunks/')) {
      final decoded = base64Decode(
        (jsonDecode(body) as Map)['dataBase64'] as String,
      );
      chunks.addAll(decoded);
      return fixture.reply(request, {
        'received': chunks.length,
        'nextChunk': int.parse(request.uri.pathSegments.last) + 1,
      });
    }
    if (request.method == 'POST' && path.endsWith('/complete')) {
      return fixture.reply(request, {
        'id': 'attachment-1',
        'size': chunks.length,
        'sha256': sha256.convert(chunks).toString(),
      });
    }
    if (request.method == 'POST' &&
        path == '/api/v1/conversations/$_group/messages') {
      messagePosts++;
      submitted.addAll((jsonDecode(body) as Map).cast<String, Object?>());
      return fixture.reply(request, {
        'duplicate': false,
        'message': {
          'conversationId': _group,
          'messageId': 'server-message',
          'seq': 1,
          'senderId': 'alice',
          'kind': submitted['kind'],
          'body': submitted['body'],
          'sentAt': '2026-11-29T00:00:00Z',
        },
      });
    }
    if (request.method == 'POST' && path.endsWith('/ack')) {
      final seq = (jsonDecode(body) as Map)['seq'];
      return fixture.reply(request, {'acknowledgedSeq': seq is int ? seq : 0});
    }
    if (request.method == 'DELETE') {
      return fixture.reply(request, {'removed': true});
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'offline image is queued, restored, uploaded and sent on reconnect',
    () async {
      final host = await _Host.start();
      final picked = await host.usePicker('photo.png');
      final first = await host.open();
      await first.selectConversation(_group);
      await first.setAiConsent(true);

      host.online = false;
      await first.refreshConversations();
      expect(first.online, isFalse);
      await first.attachFile('image');
      expect(first.selectedAttachmentName, 'photo.png');
      await first.sendSelectedAttachment();
      expect(first.error, isNull);
      expect(first.selectedAttachmentName, isNull);
      expect(first.queuedCount, 1);
      expect(first.messages.single.text, contains('photo.png'));
      expect(first.messages.single.status, '等待补传');
      expect(host.uploads, isEmpty);
      expect(await picked.exists(), isFalse, reason: 'picker copy is released');
      expect(
        Directory('${host.fixture.root.path}/pending_attachments')
            .listSync()
            .whereType<File>(),
        hasLength(1),
      );
      first.dispose();

      // The queued image survives an offline restart.
      final second = ClientRuntime();
      addTearDown(second.dispose);
      await second.initialize();
      second.reconnect?.cancel();
      await second.refreshConversations();
      expect(second.online, isFalse);
      await second.selectConversation(_group);
      expect(second.queuedCount, 1);
      expect(second.messages.single.text, contains('photo.png'));
      expect(second.messages.single.status, '等待补传');

      // Reconnect uploads it first, then submits one message and syncs it back.
      host.online = true;
      await second.refreshConversations();
      expect(host.uploads, hasLength(1));
      expect(host.messagePosts, 1);
      expect(host.submitted['kind'], 'image');
      expect((host.submitted['body'] as Map)['attachmentId'], 'attachment-1');
      expect(second.queuedCount, 0);
      expect(second.messages.single.text, contains('photo.png'));
      expect(second.messages.single.status, isNot('等待补传'));
      expect(
        Directory('${host.fixture.root.path}/pending_attachments')
            .listSync()
            .whereType<File>(),
        isEmpty,
      );
    },
  );

  test('Android vault keeps pending image bytes out of plain files', () async {
    final host = await _Host.start();
    final picked = await host.usePicker('vault.png');
    final vault = _MemoryVault();
    final first = await host.open(runtime: ClientRuntime(localVault: vault));
    await first.selectConversation(_group);
    await first.setAiConsent(true);

    host.online = false;
    await first.refreshConversations();
    expect(first.online, isFalse);
    await first.attachFile('image');
    await first.sendSelectedAttachment();
    expect(first.error, isNull);
    expect(first.queuedCount, 1);
    expect(first.messages.single.status, '等待补传');
    expect(await picked.exists(), isFalse, reason: 'picker copy is released');
    final pendingDirectory = Directory(
      '${host.fixture.root.path}/pending_attachments',
    );
    expect(
      !pendingDirectory.existsSync() ||
          pendingDirectory.listSync().whereType<File>().isEmpty,
      isTrue,
      reason: 'vault mode must not write a plaintext attachment copy',
    );
    expect(vault.records, isNotEmpty);
    first.dispose();

    final second = await host.open(runtime: ClientRuntime(localVault: vault));
    expect(second.online, isFalse);
    await second.selectConversation(_group);
    expect(second.queuedCount, 1);
    expect(second.messages.single.text, contains('vault.png'));

    host.online = true;
    await second.refreshConversations();
    expect(host.uploads, hasLength(1));
    expect(host.messagePosts, 1);
    expect(second.queuedCount, 0);
    expect(
      !pendingDirectory.existsSync() ||
          pendingDirectory.listSync().whereType<File>().isEmpty,
      isTrue,
    );
  });

  // The chat list keys every row by its id. While the outbox takes a queued
  // attachment over, the outbox row and the not-yet-retired pending row carry
  // the same id, and two rows with one key break the sliver's child order.
  test('a queued attachment is rendered once while the outbox takes it over', () async {
    final host = await _Host.start();
    await host.usePicker('photo.png');
    final rendered = <List<String>>[];
    late final ClientRuntime runtime;
    runtime = await _openWithHandoff(host, () {
      rendered.add(runtime.messages.map((row) => row.id).toList());
    });

    host.online = false;
    await runtime.refreshConversations();
    await runtime.attachFile('image');
    await runtime.sendSelectedAttachment();
    expect(runtime.messages.single.status, '等待补传');

    host.online = true;
    await runtime.refreshConversations();

    expect(rendered, isNotEmpty, reason: 'the handoff checkpoint ran');
    for (final ids in rendered) {
      expect(
        ids.toSet(),
        hasLength(ids.length),
        reason: 'duplicate rendered message ids: $ids',
      );
    }
  });

  test('a failed handoff checkpoint still renders the attachment once', () async {
    final host = await _Host.start();
    await host.usePicker('photo.png');
    final rendered = <List<String>>[];
    late final ClientRuntime runtime;
    runtime = await _openWithHandoff(host, () {
      rendered.add(runtime.messages.map((row) => row.id).toList());
      throw StateError('injected handoff checkpoint failure');
    });

    host.online = false;
    await runtime.refreshConversations();
    await runtime.attachFile('image');
    await runtime.sendSelectedAttachment();

    host.online = true;
    await runtime.refreshConversations();

    expect(rendered, isNotEmpty, reason: 'the handoff checkpoint ran');
    for (final ids in rendered) {
      expect(
        ids.toSet(),
        hasLength(ids.length),
        reason: 'duplicate rendered message ids: $ids',
      );
    }
    final ids = runtime.messages.map((row) => row.id).toList();
    expect(
      ids.toSet(),
      hasLength(ids.length),
      reason: 'duplicate rendered message ids: $ids',
    );
  });
}

/// Opens a runtime whose shell persists through a handoff hook, so a test can
/// observe the exact checkpoint that retires a queued attachment.
Future<ClientRuntime> _openWithHandoff(_Host host, void Function() onHandoff) async {
  final runtime = await host.open();
  await runtime.selectConversation(_group);
  await runtime.setAiConsent(true);
  final shell = ClientShellController(
    persistence: _PendingHandoffPersistence(
      runtime.shell.persistence,
      onHandoff,
    ),
    submit: (item) => runtime.connection!.submit(
      OutboxSubmission(item.conversationId, {
        'clientMsgId': item.clientMsgId,
        'kind': item.kind.wire,
        'body': item.body,
      }),
    ),
    requestSync: (_) async {},
  );
  await shell.initialize();
  runtime.shell = shell;
  return runtime;
}
