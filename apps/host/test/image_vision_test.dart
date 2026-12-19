import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/image/image_vision_service.dart';
import 'package:jingyu_host/src/composition/media_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/image_vision_ports.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'img-owner';
const _other = 'img-other';
const _ai = 'img-ai';
const _profile = 'img-profile';
const _conversation = 'img-direct';
const _message = 'msg-img-1';
const _attachment = 'att-img-1';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late _Ports ports;
  late ImageVisionService service;

  final pngBytes = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3];
  final pngSha = sha256.convert(pngBytes).toString();

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('image-vision-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    clock = FakeClock(DateTime.utc(2026, 12, 14, 9));
    ports = _Ports(pngBytes, pngSha);
    service = ImageVisionService(
      database: db,
      clock: clock,
      readBytes: ports.readBytes,
      recipient: ports.recipient,
      describe: ports.describe,
    );
    for (final (id, kind) in [
      (_owner, 'human'),
      (_other, 'human'),
      (_ai, 'ai'),
    ]) {
      await db.execute(
        'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
        'password_hash,failed_passwords,locked_until) VALUES(?,?,?,0,0,?,0,0)',
        [id, id, kind, kind == 'ai' ? null : 'hash'],
      );
    }
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      _profile,
      _ai,
    ]);
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      _ai,
      _owner,
    ]);
    await db.execute(
      'INSERT INTO direct_conversations VALUES(?,?,?,0)',
      [_conversation, _ai, _owner],
    );
    await db.execute(
      'INSERT INTO owner_ai_direct_grants VALUES(?,?,?,?,1,3,0)',
      [_owner, _profile, _ai, _conversation],
    );
    await db.execute(
      'INSERT INTO message_heads(conversation_id,seq) VALUES(?,1)',
      [_conversation],
    );
    await db.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
      "client_msg_id,kind,body,sent_at) VALUES(?,?,1,?,'c1','image','sealed',?)",
      [_message, _conversation, _owner, '2026-12-14T09:00:00.000Z'],
    );
    await db.execute(
      'INSERT INTO attachments(id,owner_account_id,conversation_id,kind,mime,'
      'size,sha256,rel_path,extraction_status,created_at) '
      "VALUES(?,?,?,'image','image/png',?,?,?,'none',?)",
      [
        _attachment,
        _owner,
        _conversation,
        pngBytes.length,
        pngSha,
        '$_owner/$_attachment',
        '2026-12-14T09:00:00.000Z',
      ],
    );
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> enable({bool allowRemote = false, String? remoteRecipient}) async {
    final configured = await service.configure(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      enabled: true,
      allowRemote: allowRemote,
      remoteRecipient: remoteRecipient,
      acknowledgeDisclosure: true,
    );
    expect(configured.isOk, isTrue, reason: '${configured.failureOrNull}');
  }

  Future<void> stamp({int grantRevision = 3}) => db.transaction(
    (tx) => service.stampInTx(
      tx: tx,
      sourceMessageId: _message,
      ownerAccountId: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: _conversation,
      grantRevision: grantRevision,
      body: const {'attachmentId': _attachment},
    ),
  );

  test('migration 633 creates grants and independent image stamps', () async {
    final tables = await db.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
      "('owner_ai_image_grants','owner_ai_image_sources') ORDER BY name",
    );
    expect(tables.map((row) => row['name']), [
      'owner_ai_image_grants',
      'owner_ai_image_sources',
    ]);
    final columns = await db.query('PRAGMA table_info(owner_ai_image_sources)');
    final names = columns.map((row) => row['name']! as String).toSet();
    for (final forbidden in ['description', 'summary', 'bytes', 'text']) {
      expect(names, isNot(contains(forbidden)), reason: forbidden);
    }
  });

  test('grants are default-off, owner-only and CAS protected', () async {
    final status = await service.status(owner: _owner, aiId: _profile);
    expect(status.isOk, isTrue);
    expect(status.value['enabled'], isFalse);
    expect(status.value['revision'], 0);

    final noAck = await service.configure(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      enabled: true,
      allowRemote: false,
      acknowledgeDisclosure: false,
    );
    expect(noAck.isErr, isTrue);

    await enable();
    final stale = await service.configure(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      enabled: false,
      allowRemote: false,
      acknowledgeDisclosure: true,
    );
    expect(stale.isErr, isTrue);

    final foreign = await service.status(owner: _other, aiId: _profile);
    expect(foreign.isErr, isTrue);
  });

  test('enabling with the production recipient resolver saves the grant',
      () async {
    service = ImageVisionService(
      database: db,
      clock: clock,
      readBytes: ports.readBytes,
      recipient: imageRecipientFor(
        database: db,
        cipher: AesGcmColumnCipher(List<int>.generate(32, (index) => index)),
        urlGuard: UrlGuard(resolver: (_) async => <InternetAddress>[]),
        clock: clock,
      ),
      describe: ports.describe,
    );

    await enable();

    final status = await service.status(owner: _owner, aiId: _profile);
    expect(status.isOk, isTrue);
    expect(status.value['enabled'], isTrue);
    expect(status.value['revision'], 1);
  });

  test('describe returns an in-memory, unverified description and stores none',
      () async {
    await enable();
    await stamp();
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.ok);
    expect(outcome.description, '一张猫的照片');
    expect(outcome.evidence, '视觉理解（未经事实核验）');
    expect(ports.describeCalls, 1);
    final dump = jsonEncode(await db.query('SELECT * FROM owner_ai_image_sources'));
    expect(dump, isNot(contains('一张猫的照片')));
  });

  test(
    'budget denial maps to ImageVisionStatus.budget with the od task id',
    () async {
      await enable();
      await stamp();
      ImageVisionUsage? captured;
      final metered = ImageVisionService(
        database: db,
        clock: clock,
        readBytes: ports.readBytes,
        recipient: ports.recipient,
        describe: ports.describe,
        describeWithUsage:
            ({
              required ownerId,
              required aiProfileId,
              required bytes,
              required mime,
              required allowRemote,
              required remoteRecipient,
              required usage,
            }) async {
              captured = usage;
              return err<String>(FailureCode.budgetExhausted, 'budget');
            },
      );
      final outcome = await metered.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      );
      expect(outcome.status, ImageVisionStatus.budget);
      expect(outcome.isOk, isFalse);
      expect(ports.describeCalls, 0, reason: 'the metered callback is used');
      final expectedTask =
          'od_${sha256.convert(utf8.encode(jsonEncode([_message, _profile]))).toString().substring(0, 56)}';
      expect(captured, isNotNull);
      expect(captured!.taskId, expectedTask);
      expect(captured!.requestId, '${expectedTask}_vision');
      expect(captured!.origin, 'owner');
      expect(captured!.budgetLayer, 'b2DeepChat');
      expect(captured!.allowDegradedLayer, isTrue);

      // A pending-unknown / unprovable-bound refusal is also a budget block,
      // while an ordinary model failure remains modelFailed.
      final pending = ImageVisionService(
        database: db,
        clock: clock,
        readBytes: ports.readBytes,
        recipient: ports.recipient,
        describe: ports.describe,
        describeWithUsage:
            ({
              required ownerId,
              required aiProfileId,
              required bytes,
              required mime,
              required allowRemote,
              required remoteRecipient,
              required usage,
            }) async => err<String>(
              FailureCode.unavailable,
              'pending usage',
              {'reason': 'boundUnavailable'},
            ),
      );
      expect(
        (await pending.describe(
          ownerId: _owner,
          aiProfileId: _profile,
          conversationId: _conversation,
          sourceMessageId: _message,
        )).status,
        ImageVisionStatus.budget,
      );
    },
  );

  test('without a grant nothing is read or sent', () async {
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.notAuthorized);
    expect(ports.readCalls, 0);
    expect(ports.describeCalls, 0);
  });

  test('remote recipient without independent authorization never egresses',
      () async {
    ports.recipientOverride = const ImageRecipient(
      visionEpoch: 1,
      chatEpoch: 1,
      label: 'cloud:vendor',
      remote: true,
      available: true,
    );
    await enable();
    await stamp();
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.notAuthorized);
    expect(ports.describeCalls, 0, reason: 'zero remote egress');
  });

  test('remote recipient with matching authorized label is allowed', () async {
    ports.recipientOverride = const ImageRecipient(
      visionEpoch: 1,
      chatEpoch: 1,
      label: 'cloud:vendor',
      remote: true,
      available: true,
    );
    await enable(allowRemote: true, remoteRecipient: 'cloud:vendor');
    await stamp();
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.ok);
    expect(ports.describeCalls, 1);
  });

  test('unsupported format, oversize and hash mismatch fail closed', () async {
    await enable();
    await stamp();
    ports.mimeOverride = 'image/gif';
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.unsupportedFormat,
    );
    ports.mimeOverride = null;
    ports.bytesOverride = List<int>.filled(2 * 1024 * 1024 + 1, 7);
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.tooLarge,
    );
    ports.bytesOverride = null;
    ports.shaOverride = 'f' * 64;
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.readFailed,
    );
    expect(ports.describeCalls, 0);
  });

  test('recalled or edited message is no longer eligible', () async {
    await enable();
    await stamp();
    await db.execute(
      'UPDATE messages SET recalled_at=? WHERE message_id=?',
      ['2026-12-14T09:10:00.000Z', _message],
    );
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.revoked,
    );
    expect(ports.describeCalls, 0);
  });

  test('revoke advances the generation and clears derived stamps', () async {
    await enable();
    await stamp();
    final revoked = await service.revoke(
      owner: _owner,
      aiId: _profile,
      expectedRevision: (await service.status(owner: _owner, aiId: _profile))
          .value['revision']! as int,
    );
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    expect(await db.query('SELECT * FROM owner_ai_image_sources'), isEmpty);
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.notAuthorized);
    expect(ports.describeCalls, 0);
  });

  test('recipient change invalidates the grant before clearing stamps', () async {
    await enable();
    await stamp();
    ports.recipientOverride = const ImageRecipient(
      visionEpoch: 99,
      chatEpoch: 1,
      label: 'local:8080',
      remote: false,
      available: true,
    );
    final outcome = await service.describe(
      ownerId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      sourceMessageId: _message,
    );
    expect(outcome.status, ImageVisionStatus.revoked);
    expect(await db.query('SELECT * FROM owner_ai_image_sources'), isEmpty);
    expect(ports.describeCalls, 0);
  });

  test('no vision binding and model failures degrade honestly', () async {
    await enable();
    await stamp();
    ports.recipientOverride = const ImageRecipient(
      visionEpoch: 1,
      chatEpoch: 1,
      label: 'none',
      remote: false,
      available: false,
    );
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.noVisionBinding,
    );
    ports.recipientOverride = null;
    ports.describeResult = err<String>(FailureCode.rateLimited, 'slow down');
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.rateLimited,
    );
    ports.describeResult = err<String>(FailureCode.modelUnavailable, 'down');
    expect(
      (await service.describe(
        ownerId: _owner,
        aiProfileId: _profile,
        conversationId: _conversation,
        sourceMessageId: _message,
      )).status,
      ImageVisionStatus.modelFailed,
    );
  });

  test('image messages never write the text source stamp', () async {
    await enable();
    await stamp();
    expect(await db.query('SELECT * FROM owner_ai_direct_sources'), isEmpty);
  });
}

final class _Ports {
  _Ports(this._bytes, this._sha);

  final List<int> _bytes;
  final String _sha;
  List<int>? bytesOverride;
  String? mimeOverride;
  String? shaOverride;
  ImageRecipient? recipientOverride;
  Result<String>? describeResult;
  int readCalls = 0;
  int describeCalls = 0;

  Future<Result<ImageAttachmentBytes>> readBytes({
    required String attachmentId,
    required String ownerId,
    required String conversationId,
  }) async {
    readCalls++;
    return Ok(
      ImageAttachmentBytes(
        bytes: bytesOverride ?? _bytes,
        mime: mimeOverride ?? 'image/png',
        size: (bytesOverride ?? _bytes).length,
        sha256: shaOverride ?? _sha,
      ),
    );
  }

  Future<ImageRecipient> recipient({
    required String ownerId,
    required String aiProfileId,
  }) async =>
      recipientOverride ??
      const ImageRecipient(
        visionEpoch: 1,
        chatEpoch: 1,
        label: 'local:8080',
        remote: false,
        available: true,
      );

  Future<Result<String>> describe({
    required String ownerId,
    required String aiProfileId,
    required List<int> bytes,
    required String mime,
    required bool allowRemote,
    required String? remoteRecipient,
  }) async {
    describeCalls++;
    return describeResult ?? const Ok('一张猫的照片');
  }
}
