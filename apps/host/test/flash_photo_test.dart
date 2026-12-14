import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/favorites.dart';
import 'package:jingyu_host/src/messages/flash_migrations.dart';
import 'package:jingyu_host/src/messages/flash_photos.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/pins.dart';
import 'package:jingyu_host/src/messages/reactions.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

// 合成的 PNG 头 + 填充字节；没有真实图片内容，也不需要解码。
final Uint8List _png = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
]);

/// 16kHz 单声道 16-bit PCM WAV（44 字节头 + 静音采样），只用于容器识别。
Uint8List _wav({int samples = 160}) {
  final dataLength = samples * 2;
  final bytes = Uint8List(44 + dataLength);
  final view = ByteData.sublistView(bytes);
  void ascii(int offset, String text) => bytes.setAll(offset, text.codeUnits);
  ascii(0, 'RIFF');
  view.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little); // PCM
  view.setUint16(22, 1, Endian.little); // mono
  view.setUint32(24, 16000, Endian.little);
  view.setUint32(28, 32000, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  view.setUint32(40, dataLength, Endian.little);
  return bytes;
}

/// 假成员策略：测试只关心闪照行为，成员/历史边界按需配置。
final class _Membership implements HistoryMembershipCheck {
  final Map<String, Set<String>> _members = <String, Set<String>>{};
  final Map<String, Map<String, int>> _floors = <String, Map<String, int>>{};

  void join(String conversationId, Iterable<String> accountIds) {
    _members.putIfAbsent(conversationId, () => <String>{}).addAll(accountIds);
  }

  void setFloor(String conversationId, String accountId, int seq) {
    _floors.putIfAbsent(conversationId, () => <String, int>{})[accountId] = seq;
  }

  bool _member(String accountId, String conversationId) =>
      _members[conversationId]?.contains(accountId) ?? false;

  @override
  Future<bool> canPost(String accountId, String conversationId) async =>
      _member(accountId, conversationId);

  @override
  Future<bool> canRead(String accountId, String conversationId) async =>
      _member(accountId, conversationId);

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) async {
    if (!_member(accountId, conversationId)) return null;
    return _floors[conversationId]?[accountId] ?? 1;
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late String mediaDir;
  late AttachmentService attachments;
  late SqliteMessageStore store;
  late FlashPhotoService flash;
  late BlindIndexService blind;
  late InMemoryAuditLog audit;
  late _Membership membership;
  late Pipeline pipeline;
  var serial = 0;

  const conversation = 'conversation-flash';
  const elsewhere = 'conversation-elsewhere';
  const sender = 'sender-account';
  const viewerA = 'viewer-account-a';
  const viewerB = 'viewer-account-b';
  const outsider = 'outsider-account';

  final tokens = <String, Principal>{
    'token-sender': const Principal(accountId: sender, deviceId: 'device-sender'),
    'token-a': const Principal(accountId: viewerA, deviceId: 'device-a'),
    'token-b': const Principal(accountId: viewerB, deviceId: 'device-b'),
    'token-outsider': const Principal(
      accountId: outsider,
      deviceId: 'device-outsider',
    ),
  };

  Future<Principal?> authenticate(HostRequest request) async {
    final header = request.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    return tokens[header.substring('Bearer '.length)];
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('flash-photo-');
    addTearDown(() => directory.delete(recursive: true));
    mediaDir = '${directory.path}/media';
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        flashPhotoMigration,
      ],
    );
    addTearDown(db.close);
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    addTearDown(cipher.dispose);
    clock = FakeClock(DateTime.utc(2026, 11, 30, 12));
    store = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: mediaDir,
      clock: clock,
    );
    flash = FlashPhotoService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: attachments,
    );
    blind = BlindIndexService(database: db, cipher: cipher);
    audit = InMemoryAuditLog(clock: clock);
    membership = _Membership()
      ..join(conversation, [sender, viewerA, viewerB])
      ..join(elsewhere, [sender]);

    Future<int?> historyAccess(
      Tx tx,
      String accountId,
      String conversationId, {
      required bool requirePost,
    }) => membership.firstVisibleSeq(accountId, conversationId);

    final search = MessageSearchService(
      database: db,
      store: store,
      blind: blind,
    );
    final pins = PinsService(
      database: db,
      historyAccess: historyAccess,
      writeAudit: (tx, entry) async {},
      clock: clock,
    );
    final reactions = ReactionsService(
      database: db,
      historyAccess: historyAccess,
      writeAudit: (tx, entry) async {},
      clock: clock,
    );
    final favorites = FavoritesService(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final scheduled = ScheduledMessageService(
      database: db,
      cipher: cipher,
      store: store,
      historyAccess: historyAccess,
      clock: clock,
    );
    final module = MessagesModule(
      store: store,
      authenticate: authenticate,
      scheduled: scheduled,
      reactions: reactions,
      search: search,
      pins: pins,
      blind: blind,
      favorites: favorites,
      attachments: attachments,
      flash: flash,
      clock: clock,
    );
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'test')
      ..provide<AuditLog>(audit, owner: 'test');
    await module.configure(services);
    final router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: authenticate,
      onError: (error, stack, _) => Error.throwWithStackTrace(error, stack),
    );
  });

  Future<HostResponse> post(
    String path, {
    String? token,
    Object? body,
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
    ),
  );

  Future<HostResponse> get(
    String path, {
    String? token,
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: path,
      query: query,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
    ),
  );

  String path(String template, {String? conversationId}) =>
      template.replaceFirst('{conversationId}', conversationId ?? conversation);

  Future<HostResponse> sendMessage({
    required String kind,
    required Map<String, Object?> body,
    String token = 'token-sender',
    String? conversationId,
  }) => post(
    path(Routes.messages, conversationId: conversationId),
    token: token,
    body: {
      'clientMsgId': 'client-${++serial}',
      'kind': kind,
      'body': body,
    },
  );

  Future<HostResponse> sendFlash(
    Object? attachmentId, {
    String token = 'token-sender',
    String? conversationId,
    Map<String, Object?>? body,
  }) => sendMessage(
    kind: 'flash',
    token: token,
    conversationId: conversationId,
    body: body ?? {'attachmentId': attachmentId},
  );

  Future<HostResponse> openFlash(
    String messageId, {
    String? token = 'token-a',
    String? conversationId,
  }) => post(
    path(
      Routes.messageFlashPhoto,
      conversationId: conversationId,
    ).replaceFirst('{messageId}', messageId),
    token: token,
  );

  Future<HostResponse> consumeFlash(
    String messageId, {
    String? token = 'token-b',
    String? conversationId,
  }) => post(
    path(
      Routes.messageFlashPhotoConsume,
      conversationId: conversationId,
    ).replaceFirst('{messageId}', messageId),
    token: token,
  );

  Future<List<Map<String, Object?>>> syncMessages(
    String token, {
    String? conversationId,
  }) async {
    final response = await get(
      path(Routes.sync, conversationId: conversationId),
      token: token,
      query: const {'afterSeq': '0', 'limit': '100'},
    );
    expect(response.status, 200, reason: '${response.json}');
    return ((response.json as Map)['messages'] as List)
        .cast<Map<String, Object?>>();
  }

  Future<String> upload({
    Uint8List? bytes,
    String mime = 'image/png',
    String kind = 'image',
    String owner = sender,
    String conversationId = conversation,
  }) async {
    final payload = bytes ?? _png;
    final start = (await attachments.initiateUpload(
      ownerAccountId: owner,
      mime: mime,
      size: payload.length,
      kind: kind,
      conversationId: conversationId,
    )).unwrap();
    final uploadId = start['uploadId'] as String;
    final chunkSize = start['chunkSize'] as int;
    for (var offset = 0; offset < payload.length; offset += chunkSize) {
      final end = offset + chunkSize;
      (await attachments.uploadChunk(
        ownerAccountId: owner,
        uploadId: uploadId,
        index: offset ~/ chunkSize,
        bytes: Uint8List.sublistView(
          payload,
          offset,
          end < payload.length ? end : payload.length,
        ),
      )).unwrap();
    }
    return (await attachments.completeUpload(
      ownerAccountId: owner,
      uploadId: uploadId,
    )).unwrap()['id']
        as String;
  }

  String messageIdOf(HostResponse response) {
    expect(response.status, 200, reason: '${response.json}');
    return ((response.json as Map)['message'] as Map)['messageId'] as String;
  }

  Future<void> seedSocialMembers(List<String> accountIds) async {
    await db.execute(
      'INSERT OR REPLACE INTO social_conversations('
      'id, owner_account_id, name, history_visibility, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      [conversation, sender, 'Flash group', 'all', 0],
    );
    for (final accountId in accountIds) {
      await db.execute(
        'INSERT OR REPLACE INTO social_members('
        'conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, ?, ?)',
        [conversation, accountId, 0, 1],
      );
    }
  }

  Future<void> insertOversizedAttachment(String attachmentId) async {
    await db.execute(
      'INSERT INTO attachments('
      'id, owner_account_id, conversation_id, kind, mime, size, sha256, '
      'rel_path, extraction_status, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        attachmentId,
        sender,
        conversation,
        'image',
        'image/png',
        FlashPhotoService.maxImageBytes + 1,
        'a' * 64,
        '$sender/$attachmentId',
        'unsupported',
        clock.now().toUtc().toIso8601String(),
      ],
    );
  }

  test('send validates attachment ownership, kind, conversation and body', () async {
    final image = await upload();
    final fileKind = await upload(kind: 'file');
    final otherOwner = await upload(owner: viewerA);
    final otherConversation = await upload(conversationId: elsewhere);
    await insertOversizedAttachment('oversized-attachment');

    expect(
      (await sendFlash(image, body: {'attachmentId': image, 'extra': 1})).status,
      400,
      reason: 'only {attachmentId} is allowed',
    );
    expect(
      (await sendFlash(
        image,
        body: {'attachmentId': image, 'mentionAccountIds': <String>[]},
      )).status,
      400,
      reason: 'flash cannot carry mentions',
    );
    expect((await sendFlash(image, body: const {})).status, 400);
    expect((await sendFlash(fileKind)).status, 400, reason: 'not an image');
    expect((await sendFlash(otherOwner)).status, 404);
    expect((await sendFlash(otherConversation)).status, 400);
    expect((await sendFlash('oversized-attachment')).status, 400);
    expect((await sendFlash('unknown-attachment')).status, 404);
    expect((await sendFlash(image, token: 'token-outsider')).status, 404);
  });

  test('send registers the flash row and skips the search blind index', () async {
    final attachmentId = await upload();
    final response = await sendFlash(attachmentId);
    final messageId = messageIdOf(response);
    expect(((response.json as Map)['message'] as Map)['kind'], 'flash');
    expect(
      ((response.json as Map)['message'] as Map)['body'],
      {'attachmentId': attachmentId},
    );

    final rows = await db.query(
      'SELECT * FROM flash_photos WHERE message_id = ?',
      [messageId],
    );
    expect(rows, hasLength(1));
    expect(rows.single['conversation_id'], conversation);
    expect(rows.single['sender_id'], sender);
    expect(rows.single['attachment_id'], attachmentId);
    final createdAt = DateTime.parse(rows.single['created_at'] as String);
    final expiresAt = DateTime.parse(rows.single['expires_at'] as String);
    expect(expiresAt.difference(createdAt), const Duration(days: 7));

    expect(
      await db.query(
        'SELECT * FROM message_search_tokens WHERE message_id = ?',
        [messageId],
      ),
      isEmpty,
      reason: 'flash body never enters the blind index',
    );
  });

  test('send is idempotent per clientMsgId and registers once', () async {
    final attachmentId = await upload();
    final body = {
      'clientMsgId': 'duplicate-flash',
      'kind': 'flash',
      'body': {'attachmentId': attachmentId},
    };
    final first = await post(path(Routes.messages), token: 'token-sender', body: body);
    final second = await post(path(Routes.messages), token: 'token-sender', body: body);
    expect(first.status, 200);
    expect(second.status, 200);
    expect((second.json as Map)['duplicate'], isTrue);
    expect(await db.query('SELECT * FROM flash_photos'), hasLength(1));
    expect(await syncMessages('token-sender'), hasLength(1));
  });

  test('open returns bounded bytes exactly once and sets a 5s window', () async {
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));

    final response = await openFlash(messageId);
    expect(response.status, 200, reason: '${response.json}');
    expect(response.json, {
      'mime': 'image/png',
      'size': _png.length,
      'sha256': sha256.convert(_png).toString(),
      'dataBase64': base64Encode(_png),
      'expiresInMs': 5000,
    });
    expect(response.headers['Cache-Control'], 'no-store');
    expect(response.headers['X-Content-Type-Options'], 'nosniff');

    final views = await db.query(
      'SELECT * FROM flash_photo_views WHERE message_id = ?',
      [messageId],
    );
    expect(views, hasLength(1));
    expect(views.single['viewer_id'], viewerA);

    expect(
      (await openFlash(messageId)).status,
      404,
      reason: 'one explicit open per viewer',
    );
    expect((await openFlash(messageId, token: 'token-sender')).status, 200);
  });

  test('two viewers burn independently around the FakeClock window', () async {
    final messageId = messageIdOf(await sendFlash(await upload()));

    expect((await openFlash(messageId, token: 'token-a')).status, 200);
    expect((await openFlash(messageId, token: 'token-a')).status, 404);

    clock.advance(const Duration(seconds: 4));
    expect(
      (await syncMessages('token-a')).map((m) => m['messageId']),
      [messageId],
      reason: 'inside the 5s display window',
    );

    clock.advance(const Duration(seconds: 1));
    expect(await syncMessages('token-a'), isEmpty);
    expect(
      (await syncMessages('token-b')).map((m) => m['messageId']),
      [messageId],
      reason: 'viewer B is unaffected',
    );
    expect((await openFlash(messageId, token: 'token-b')).status, 200);
    expect(await syncMessages('token-b'), hasLength(1));
  });

  test('sync walks past fully hidden flash pages instead of empty+hasMore', () async {
    final firstId = messageIdOf(await sendFlash(await upload()));
    final secondId = messageIdOf(await sendFlash(await upload()));
    // Burn both flash rows for viewer A only.
    expect((await openFlash(firstId)).status, 200);
    expect((await openFlash(secondId)).status, 200);
    clock.advance(const Duration(seconds: 5));
    final textId = messageIdOf(
      await sendMessage(
        kind: 'text',
        body: {'text': 'visible after a burned flash page'},
      ),
    );

    final response = await get(
      path(Routes.sync),
      token: 'token-a',
      query: const {'afterSeq': '0', 'limit': '2'},
    );
    expect(response.status, 200, reason: '${response.json}');
    final json = response.json as Map;
    final messages = (json['messages'] as List).cast<Map<String, Object?>>();
    expect(messages.map((m) => m['messageId']), [textId]);
    expect(messages.single['seq'], 3);
    expect(json['hasMore'], isFalse, reason: 'a page never lies about more');
    expect(
      json['nextAfterSeq'],
      3,
      reason: 'the scanned cursor includes the two hidden flash rows',
    );

    // An unburned viewer keeps the old single-page behavior.
    final untouched = await get(
      path(Routes.sync),
      token: 'token-b',
      query: const {'afterSeq': '0', 'limit': '2'},
    );
    expect(untouched.status, 200, reason: '${untouched.json}');
    expect((untouched.json as Map)['messages'] as List, hasLength(2));
    expect((untouched.json as Map)['hasMore'], isTrue);
  });

  test('sync keeps reporting more when the flash scan cap leaves data', () async {
    for (var i = 0; i < 100; i++) {
      final id = messageIdOf(await sendFlash(await upload()));
      expect((await openFlash(id)).status, 200);
    }
    clock.advance(const Duration(seconds: 5));
    final textId = messageIdOf(
      await sendMessage(kind: 'text', body: {'text': 'after the scan cap'}),
    );

    // One hidden row per page: the 100-page scan cap is reached while the text
    // row is still unread, so the response must allow the client to continue.
    final capped = await get(
      path(Routes.sync),
      token: 'token-a',
      query: const {'afterSeq': '0', 'limit': '1'},
    );
    expect(capped.status, 200, reason: '${capped.json}');
    final cappedJson = capped.json as Map;
    expect(cappedJson['messages'], isEmpty);
    expect(cappedJson['hasMore'], isTrue);
    expect(cappedJson['nextAfterSeq'], 100);

    final resumed = await get(
      path(Routes.sync),
      token: 'token-a',
      query: const {'afterSeq': '100', 'limit': '1'},
    );
    expect(resumed.status, 200, reason: '${resumed.json}');
    final resumedJson = resumed.json as Map;
    expect((resumedJson['messages'] as List).map((m) => m['messageId']), [
      textId,
    ]);
    expect(resumedJson['hasMore'], isFalse);
  });

  test('sync reports the scanned cursor for a hidden gap between visible rows', () async {
    final beforeId = messageIdOf(
      await sendMessage(kind: 'text', body: {'text': 'before'}),
    );
    final flashId = messageIdOf(await sendFlash(await upload()));
    expect((await openFlash(flashId)).status, 200);
    clock.advance(const Duration(seconds: 5));
    final afterId = messageIdOf(
      await sendMessage(kind: 'text', body: {'text': 'after'}),
    );

    final response = await get(
      path(Routes.sync),
      token: 'token-a',
      query: const {'afterSeq': '0', 'limit': '100'},
    );
    expect(response.status, 200, reason: '${response.json}');
    final json = response.json as Map;
    final messages = (json['messages'] as List).cast<Map<String, Object?>>();
    expect(messages.map((m) => m['messageId']), [beforeId, afterId]);
    expect(messages.map((m) => m['seq']), [1, 3]);
    expect(json['nextAfterSeq'], 3);
    expect(json['hasMore'], isFalse);
  });

  test('consume is 409 before open, idempotent after and hides sync', () async {
    final messageId = messageIdOf(await sendFlash(await upload()));

    final before = await consumeFlash(messageId, token: 'token-b');
    expect(before.status, 409, reason: '${before.json}');
    expect(before.json, {'error': 'conflict'});
    expect((await consumeFlash(messageId, token: 'token-outsider')).status, 404);

    expect((await openFlash(messageId, token: 'token-b')).status, 200);
    final first = await consumeFlash(messageId, token: 'token-b');
    expect(first.status, 200);
    expect(first.json, {'consumed': true});
    expect((await consumeFlash(messageId, token: 'token-b')).status, 200);
    expect(await syncMessages('token-b'), isEmpty);
    expect((await syncMessages('token-a')).map((m) => m['messageId']), [messageId]);
  });

  test('concurrent opens hand bytes to exactly one viewer', () async {
    final messageId = messageIdOf(await sendFlash(await upload()));
    final responses = await Future.wait([
      openFlash(messageId, token: 'token-a'),
      openFlash(messageId, token: 'token-a'),
    ]);
    expect(responses.map((response) => response.status).toList()..sort(), [
      200,
      404,
    ]);
  });

  test('sender keeps the placeholder row after burning own view', () async {
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));
    expect((await syncMessages('token-sender')).map((m) => m['messageId']), [
      messageId,
    ]);

    expect((await openFlash(messageId, token: 'token-sender')).status, 200);
    clock.advance(const Duration(seconds: 5));
    expect(await syncMessages('token-sender'), isEmpty);
    expect(
      await db.query('SELECT * FROM messages WHERE message_id = ?', [messageId]),
      hasLength(1),
      reason: 'message row is kept for seq stability',
    );
    expect(
      await db.query('SELECT * FROM flash_photos WHERE message_id = ?', [
        messageId,
      ]),
      hasLength(1),
    );
  });

  test('seven-day expiry hides for everyone and deletes the attachment', () async {
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));
    final blob = File('$mediaDir/$sender/$attachmentId');
    expect(await blob.exists(), isTrue);

    clock.advance(const Duration(days: 7));
    expect(await syncMessages('token-sender'), isEmpty);
    expect(await syncMessages('token-a'), isEmpty);
    expect(await blob.exists(), isFalse);
    expect(
      await db.query('SELECT * FROM attachments WHERE id = ?', [attachmentId]),
      isEmpty,
    );
    expect(
      await db.query('SELECT * FROM flash_photos WHERE message_id = ?', [
        messageId,
      ]),
      hasLength(1),
      reason: 'flash row is retained as a tombstone',
    );
    expect((await openFlash(messageId)).status, 404);
  });

  test('all current members burning deletes the attachment file', () async {
    await seedSocialMembers([sender, viewerA]);
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));
    final blob = File('$mediaDir/$sender/$attachmentId');

    expect((await openFlash(messageId, token: 'token-a')).status, 200);
    expect((await consumeFlash(messageId, token: 'token-a')).status, 200);
    expect(await blob.exists(), isTrue, reason: 'sender has not burned yet');
    expect((await openFlash(messageId, token: 'token-sender')).status, 200);
    expect((await consumeFlash(messageId, token: 'token-sender')).status, 200);
    expect(await blob.exists(), isFalse);
    expect(await syncMessages('token-a'), isEmpty);
    expect(await syncMessages('token-sender'), isEmpty);
  });

  test('history floor and non-members cannot open or consume', () async {
    final firstId = messageIdOf(await sendFlash(await upload()));
    membership.setFloor(conversation, viewerA, 2);
    expect(await syncMessages('token-a'), isEmpty);
    expect((await openFlash(firstId)).status, 404);
    expect((await consumeFlash(firstId, token: 'token-a')).status, 404);

    final secondId = messageIdOf(await sendFlash(await upload()));
    expect((await openFlash(secondId)).status, 200);

    expect(
      (await get(
        path(Routes.sync),
        token: 'token-outsider',
        query: const {'afterSeq': '0', 'limit': '100'},
      )).status,
      404,
    );
    expect((await openFlash(secondId, token: 'token-outsider')).status, 404);
    expect(
      (await consumeFlash(secondId, token: 'token-outsider')).status,
      404,
    );
    expect((await openFlash(secondId, token: null)).status, 401);
  });

  test('unregistered and recalled flash messages stay hidden', () async {
    final attachmentId = await upload();
    final unregistered = (await store.append(
      conversationId: conversation,
      senderId: sender,
      clientMsgId: 'direct-flash',
      kind: MessageKind.flash,
      body: {'attachmentId': attachmentId},
    )).unwrap();
    expect(await syncMessages('token-a'), isEmpty);
    expect((await openFlash(unregistered.message.messageId)).status, 404);

    final messageId = messageIdOf(await sendFlash(await upload()));
    final recall = await post(
      path(Routes.messageRecall).replaceFirst('{messageId}', messageId),
      token: 'token-sender',
    );
    expect(recall.status, 200, reason: '${recall.json}');
    expect((await openFlash(messageId)).status, 404);
  });

  test('flash rows never reach pin, reaction, edit, favorite or search', () async {
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));

    final pin = await post(
      path(Routes.messagePin).replaceFirst('{messageId}', messageId),
      token: 'token-a',
    );
    expect(pin.status, 404, reason: '${pin.json}');
    final react = await post(
      path(Routes.messageReactions).replaceFirst('{messageId}', messageId),
      token: 'token-a',
      body: {'emoji': '👍'},
    );
    expect(react.status, 404, reason: '${react.json}');
    final reactions = await get(
      path(Routes.messageReactions).replaceFirst('{messageId}', messageId),
      token: 'token-a',
    );
    expect(reactions.status, 404);
    final edit = await post(
      path(Routes.messageEdit).replaceFirst('{messageId}', messageId),
      token: 'token-sender',
      body: {
        'body': {'text': 'edited'},
      },
    );
    expect(edit.status, 404, reason: '${edit.json}');
    final favorite = await post(
      Routes.favorites,
      token: 'token-a',
      body: {
        'kind': 'message',
        'messageId': messageId,
        'conversationId': conversation,
      },
    );
    expect(favorite.status, 404, reason: '${favorite.json}');

    final search = await get(
      Routes.search,
      token: 'token-a',
      query: const {'q': 'attachmentId', 'limit': '50'},
    );
    expect(search.status, 200, reason: '${search.json}');
    expect((search.json as Map)['hits'], isEmpty);
    final flashSearch = await get(
      Routes.search,
      token: 'token-a',
      query: const {'q': 'attachmentId', 'limit': '50', 'kind': 'flash'},
    );
    expect(flashSearch.status, 200);
    expect((flashSearch.json as Map)['hits'], isEmpty);
  });

  test('flash messages cannot be scheduled', () async {
    final attachmentId = await upload();
    final response = await post(
      path(Routes.scheduledMessages),
      token: 'token-sender',
      body: {
        'kind': 'flash',
        'body': {'attachmentId': attachmentId},
        'deliverAt': clock.now().add(const Duration(hours: 1)).toUtc().toIso8601String(),
      },
    );
    expect(response.status, 400, reason: '${response.json}');
  });

  test('audit records ids only for send and one-time view', () async {
    final attachmentId = await upload();
    final messageId = messageIdOf(await sendFlash(attachmentId));
    final sent = audit.entries
        .where((entry) => entry.action == 'message.flash.send')
        .toList();
    expect(sent, hasLength(1));
    expect(sent.single.targetKind, 'message');
    expect(sent.single.targetId, messageId);
    expect(sent.single.meta, {'conversationId': conversation});

    expect((await openFlash(messageId, token: 'token-a')).status, 200);
    final consumed = audit.entries
        .where((entry) => entry.action == 'message.flash.consume')
        .toList();
    expect(consumed, hasLength(1));
    expect(consumed.single.targetId, messageId);
    expect(consumed.single.meta, {
      'conversationId': conversation,
      'viewerId': viewerA,
    });
    final encoded = jsonEncode([
      for (final entry in audit.entries)
        {'action': entry.action, 'meta': entry.meta},
    ]);
    expect(encoded, isNot(contains('dataBase64')));
    expect(encoded, isNot(contains(base64Encode(_png))));
  });

  test('voice attachments accept WAV and reject mislabelled containers', () async {
    final wav = _wav();
    final wavId = await upload(bytes: wav, mime: 'audio/wav', kind: 'voice');
    final messageId = messageIdOf(
      await sendMessage(
        kind: 'audio',
        body: {'attachmentId': wavId},
      ),
    );
    final response = await get(
      path(
        Routes.messageVoiceAttachment,
      ).replaceFirst('{messageId}', messageId),
      token: 'token-a',
    );
    expect(response.status, 200, reason: '${response.json}');
    expect(response.json, {
      'mime': 'audio/wav',
      'size': wav.length,
      'sha256': sha256.convert(wav).toString(),
      'dataBase64': base64Encode(wav),
    });

    final mislabelled = await upload(
      bytes: _png,
      mime: 'audio/wav',
      kind: 'voice',
    );
    final mislabelledMessage = messageIdOf(
      await sendMessage(
        kind: 'audio',
        body: {'attachmentId': mislabelled},
      ),
    );
    final hidden = await get(
      path(
        Routes.messageVoiceAttachment,
      ).replaceFirst('{messageId}', mislabelledMessage),
      token: 'token-a',
    );
    expect(hidden.status, 404, reason: '${hidden.json}');
  });
}
