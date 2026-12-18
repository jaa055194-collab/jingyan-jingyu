/// R3/G4b focused tests for the authorized delivery staging primitive in
/// [AttachmentService] (`DeliveredAttachment`, `stageDeliveredBytes`,
/// `stageDeliveredCopy`) on real SQLite and a real media directory.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AttachmentService service;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-g4b-delivery-');
    db = await SqliteDatabase.open(
      '${dir.path}/db.sqlite',
      migrations: [...allMigrations, ...messagesMigrations],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 18, 10));
    service = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${dir.path}/media',
      clock: clock,
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await dir.delete(recursive: true);
  });

  File blobOf(DeliveredAttachment delivered) =>
      File('${dir.path}/media/${delivered.relPath}');

  test(
    'staged bytes are encrypted-extracted, bounded and discardable',
    () async {
      final bytes = utf8.encode('delivered attachment body');
      final staged = await service.stageDeliveredBytes(
        ownerAccountId: 'ai-1',
        conversationId: 'conv-1',
        mime: 'text/plain',
        bytes: bytes,
      );
      expect(staged.isOk, isTrue, reason: '${staged.failureOrNull}');
      final delivered = staged.value;
      expect(delivered.ownerAccountId, 'ai-1');
      expect(delivered.conversationId, 'conv-1');
      expect(delivered.kind, 'file');
      expect(delivered.mime, 'text/plain');
      expect(delivered.size, bytes.length);
      expect(delivered.sha256, sha256.convert(bytes).toString());
      expect(delivered.relPath, 'ai-1/${delivered.attachmentId}');
      expect(delivered.extractionStatus, 'extracted');
      expect(blobOf(delivered).existsSync(), isTrue);
      expect(blobOf(delivered).readAsBytesSync(), bytes);
      // Staging alone creates no metadata row.
      expect(await db.query('SELECT * FROM attachments'), isEmpty);

      // Discarding removes the staged blob and is idempotent.
      await delivered.discard();
      expect(blobOf(delivered).existsSync(), isFalse);
      await delivered.discard();

      final second = (await service.stageDeliveredBytes(
        ownerAccountId: 'ai-1',
        conversationId: 'conv-1',
        mime: 'text/plain',
        bytes: bytes,
      )).value;
      await db.transaction((tx) => second.insertInTransaction(tx));
      final rows = await db.query('SELECT * FROM attachments WHERE id = ?', [
        second.attachmentId,
      ]);
      expect(rows, hasLength(1));
      final row = rows.single;
      expect(row['owner_account_id'], 'ai-1');
      expect(row['conversation_id'], 'conv-1');
      expect(row['kind'], 'file');
      expect(row['mime'], 'text/plain');
      expect(row['size'], bytes.length);
      expect(row['sha256'], sha256.convert(bytes).toString());
      expect(row['rel_path'], second.relPath);
      expect(row['extraction_status'], 'extracted');
      expect(row['created_at'], clock.now().toUtc().toIso8601String());
      final sealed = row['extracted_text'];
      expect(sealed, isA<String>());
      final plain = cipher.decrypt(
        sealed! as String,
        aad: 'attachments:text:${second.attachmentId}',
      );
      expect(plain.isOk, isTrue);
      expect(plain.value, 'delivered attachment body');
      expect(blobOf(second).existsSync(), isTrue);
    },
  );

  test(
    'delivery staging rejects empty, over-limit and malformed input',
    () async {
      Future<void> expectInvalid(
        Future<Result<DeliveredAttachment>> Function() stage,
      ) async {
        final result = await stage();
        expect(result.isErr, isTrue);
        expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      }

      await expectInvalid(
        () => service.stageDeliveredBytes(
          ownerAccountId: 'ai-1',
          conversationId: 'conv-1',
          mime: 'text/plain',
          bytes: const [],
        ),
      );
      await expectInvalid(
        () => service.stageDeliveredBytes(
          ownerAccountId: 'ai-1',
          conversationId: 'conv-1',
          mime: '',
          bytes: utf8.encode('x'),
        ),
      );
      await expectInvalid(
        () => service.stageDeliveredBytes(
          ownerAccountId: 'ai-1',
          conversationId: 'conv-1',
          mime: 'text/plain',
          bytes: List<int>.filled(512 * 1024 + 1, 65),
        ),
      );
      final media = Directory('${dir.path}/media');
      expect(media.existsSync(), isFalse);
    },
  );

  test(
    'copy stages an independent delivery copy of an owner attachment',
    () async {
      final bytes = utf8.encode('report bytes');
      final upload = (await service.initiateUpload(
        ownerAccountId: 'owner-1',
        mime: 'text/plain',
        size: bytes.length,
        kind: 'file',
        conversationId: 'conv-1',
      )).value;
      final uploadId = upload['uploadId']! as String;
      expect(
        (await service.uploadChunk(
          ownerAccountId: 'owner-1',
          uploadId: uploadId,
          index: 0,
          bytes: bytes,
        )).isOk,
        isTrue,
      );
      final sourceId =
          (await service.completeUpload(
                ownerAccountId: 'owner-1',
                uploadId: uploadId,
              )).value['id']!
              as String;

      final copied = await service.stageDeliveredCopy(
        sourceOwnerAccountId: 'owner-1',
        sourceAttachmentId: sourceId,
        targetOwnerAccountId: 'ai-1',
        conversationId: 'conv-1',
      );
      expect(copied.isOk, isTrue, reason: '${copied.failureOrNull}');
      final delivered = copied.value;
      expect(delivered.attachmentId, isNot(sourceId));
      expect(delivered.ownerAccountId, 'ai-1');
      expect(delivered.conversationId, 'conv-1');
      expect(delivered.kind, 'file');
      expect(delivered.mime, 'text/plain');
      expect(delivered.size, bytes.length);
      expect(delivered.sha256, sha256.convert(bytes).toString());
      expect(delivered.extractionStatus, 'extracted');
      expect(delivered.relPath, 'ai-1/${delivered.attachmentId}');
      expect(blobOf(delivered).existsSync(), isTrue);
      expect(blobOf(delivered).readAsBytesSync(), bytes);

      await db.transaction((tx) => delivered.insertInTransaction(tx));
      final deliveredRow = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [delivered.attachmentId],
      )).single;
      expect(deliveredRow['owner_account_id'], 'ai-1');
      expect(deliveredRow['conversation_id'], 'conv-1');
      expect(deliveredRow['kind'], 'file');
      // The source row remains the owner's original attachment.
      final sourceRow = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [sourceId],
      )).single;
      expect(sourceRow['owner_account_id'], 'owner-1');
      expect(sourceRow['conversation_id'], 'conv-1');

      // Foreign owner or foreign conversation is a uniform notFound and stages
      // no new file.
      final before = await db.query('SELECT COUNT(*) AS n FROM attachments');
      final filesBefore = Directory(
        '${dir.path}/media',
      ).listSync(recursive: true).whereType<File>().length;
      final wrongOwner = await service.stageDeliveredCopy(
        sourceOwnerAccountId: 'other-owner',
        sourceAttachmentId: sourceId,
        targetOwnerAccountId: 'ai-1',
        conversationId: 'conv-1',
      );
      expect(wrongOwner.isErr, isTrue);
      expect(wrongOwner.failureOrNull!.code, FailureCode.notFound);
      final wrongConversation = await service.stageDeliveredCopy(
        sourceOwnerAccountId: 'owner-1',
        sourceAttachmentId: sourceId,
        targetOwnerAccountId: 'ai-1',
        conversationId: 'conv-other',
      );
      expect(wrongConversation.isErr, isTrue);
      expect(wrongConversation.failureOrNull!.code, FailureCode.notFound);
      final missing = await service.stageDeliveredCopy(
        sourceOwnerAccountId: 'owner-1',
        sourceAttachmentId: 'att-missing',
        targetOwnerAccountId: 'ai-1',
        conversationId: 'conv-1',
      );
      expect(missing.isErr, isTrue);
      expect(missing.failureOrNull!.code, FailureCode.notFound);
      expect(await db.query('SELECT COUNT(*) AS n FROM attachments'), before);
      expect(
        Directory(
          '${dir.path}/media',
        ).listSync(recursive: true).whereType<File>().length,
        filesBefore,
      );

      // A source whose stored digest no longer matches the blob fails closed.
      await db.execute("UPDATE attachments SET sha256 = ? WHERE id = ?", [
        '0' * 64,
        sourceId,
      ]);
      final tampered = await service.stageDeliveredCopy(
        sourceOwnerAccountId: 'owner-1',
        sourceAttachmentId: sourceId,
        targetOwnerAccountId: 'ai-1',
        conversationId: 'conv-1',
      );
      expect(tampered.isErr, isTrue);
      expect(tampered.failureOrNull!.code, FailureCode.notFound);
    },
  );
}
