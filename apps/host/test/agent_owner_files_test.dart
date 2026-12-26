import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_file_routes.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_files.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AttachmentService attachments;
  late AgentOwnerFileService service;
  late Router router;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-owner-files-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 12, 10));
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
    );
    await db.execute(
      "INSERT INTO account VALUES('owner','Owner','human',0,0,'hash',0,0)",
    );
    await db.execute(
      "INSERT INTO account VALUES('other','Other','human',0,0,'hash',0,0)",
    );
    service = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      policy: const AgentOwnerFilePolicy(
        maxOwnerBytes: 10,
        maxOwnerFiles: 2,
        maxWritesPerRun: 1,
      ),
    );
    router = Router();
    mountAgentOwnerFileRoutes(
      router,
      service: service,
      authenticate: (request) async => request.principal,
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<OwnerFileItem> save({
    String runId = 'run-1',
    String key = 'key-1',
    String name = 'report.txt',
    String mime = 'text/plain',
    String text = 'hello',
  }) async {
    final result = await service.save(
      ownerId: 'owner',
      runId: runId,
      idempotencyKey: key,
      name: name,
      mime: mime,
      content: utf8.encode(text),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<HostResponse> route(
    String method,
    String path, {
    String owner = 'owner',
    Map<String, String> query = const {},
  }) async {
    final match = router.match(method, path);
    expect(match, isNotNull);
    return match!.handler(
      HostRequest(
        method: method,
        path: path,
        query: query,
        principal: Principal(accountId: owner, deviceId: 'device'),
        pathParams: match.pathParams,
      ),
    );
  }

  test('save uses the owner attachment library and is idempotent', () async {
    final first = await save();
    final duplicate = await save();
    expect(duplicate.attachmentId, first.attachmentId);
    expect(duplicate.duplicate, isTrue);
    expect(await db.query('SELECT * FROM owner_files'), hasLength(1));
    expect(await db.query('SELECT * FROM attachments'), hasLength(1));
    final row = (await db.query('SELECT * FROM attachments')).single;
    expect(row['owner_account_id'], 'owner');
    expect(row['kind'], 'text');
    expect(row['conversation_id'], isNull);
    expect(row['mime'], 'text/plain');
    expect(row['size'], 5);
    final blob = File('${directory.path}/media/${row['rel_path']}');
    expect(await blob.readAsString(), 'hello');
    final name = (await db.query(
      'SELECT name FROM owner_files',
    )).single['name'];
    expect(name, isNot('report.txt'));
  });

  test('RTF saves and reads back with escaped Unicode', () async {
    final large = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      policy: const AgentOwnerFilePolicy(
        maxOwnerBytes: 4096,
        maxOwnerFiles: 4,
        maxWritesPerRun: 4,
      ),
    );
    const text = r'{\rtf1\ansi\u20013?\u25991?}';
    final saved = await large.save(
      ownerId: 'owner',
      runId: 'run-rtf',
      idempotencyKey: 'rtf',
      name: 'self-introduction.rtf',
      mime: 'application/rtf',
      content: utf8.encode(text),
    );
    expect(saved.isOk, isTrue, reason: '${saved.failureOrNull}');
    final read = await large.read(
      ownerId: 'owner',
      attachmentId: saved.value.attachmentId,
    );
    expect(read.isOk, isTrue, reason: '${read.failureOrNull}');
    expect(utf8.decode(read.value.bytes), text);
  });

  test('RTF requires a .rtf name and an ASCII RTF envelope', () async {
    final large = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      policy: const AgentOwnerFilePolicy(
        maxOwnerBytes: 4096,
        maxOwnerFiles: 4,
        maxWritesPerRun: 4,
      ),
    );
    for (final (name, text) in [
      ('self-introduction.docx', r'{\rtf1}'),
      ('self-introduction.rtf', 'plain text'),
      ('self-introduction.rtf', '{\rtf1 中文}'),
    ]) {
      final result = await large.save(
        ownerId: 'owner',
        runId: 'run-rtf-invalid',
        idempotencyKey: 'invalid-$name-$text',
        name: name,
        mime: 'application/rtf',
        content: utf8.encode(text),
      );
      expect(result.isErr, isTrue, reason: '$name $text');
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    }
  });

  test(
    'invalid names, unsupported mime and oversized text write nothing',
    () async {
      for (final name in ['../escape.txt', 'a/b.txt', 'bad\nname', 'x' * 201]) {
        final result = await service.save(
          ownerId: 'owner',
          runId: 'run-invalid',
          idempotencyKey: 'invalid-$name',
          name: name,
          mime: 'text/plain',
          content: utf8.encode('x'),
        );
        expect(result.isErr, isTrue, reason: name);
        expect(result.failureOrNull?.code, FailureCode.invalidArgument);
      }
      final mime = await service.save(
        ownerId: 'owner',
        runId: 'run-invalid',
        idempotencyKey: 'invalid-mime',
        name: 'ok.txt',
        mime: 'application/octet-stream',
        content: utf8.encode('x'),
      );
      expect(mime.isErr, isTrue);
      final oversized = await service.save(
        ownerId: 'owner',
        runId: 'run-invalid',
        idempotencyKey: 'invalid-size',
        name: 'ok.txt',
        mime: 'text/plain',
        content: List<int>.filled(256 * 1024 + 1, 97),
      );
      expect(oversized.isErr, isTrue);
      expect(await db.query('SELECT * FROM attachments'), isEmpty);
      expect(
        await db.query(
          "SELECT * FROM attachment_uploads WHERE status='pending'",
        ),
        isEmpty,
      );
    },
  );

  test(
    'owner byte/frequency budget is neutral and reads/deletes still work',
    () async {
      final first = await save(text: '1234567890');
      final frequency = await service.save(
        ownerId: 'owner',
        runId: 'run-1',
        idempotencyKey: 'key-2',
        name: 'second.txt',
        mime: 'text/plain',
        content: utf8.encode('x'),
      );
      expect(frequency.failureOrNull?.code, FailureCode.rateLimited);
      final bytes = await service.save(
        ownerId: 'owner',
        runId: 'run-2',
        idempotencyKey: 'key-3',
        name: 'second.txt',
        mime: 'text/plain',
        content: utf8.encode('x'),
      );
      expect(bytes.failureOrNull?.code, FailureCode.rateLimited);
      expect(bytes.failureOrNull?.message, 'owner_file_budget_exceeded');
      expect(await db.query('SELECT * FROM attachments'), hasLength(1));
      expect(
        await db.query(
          "SELECT * FROM attachment_uploads WHERE status='pending'",
        ),
        isEmpty,
      );
      final read = await service.read(
        ownerId: 'owner',
        attachmentId: first.attachmentId,
      );
      expect(utf8.decode(read.value.bytes), '1234567890');
      final deleted = await service.delete(
        ownerId: 'owner',
        attachmentId: first.attachmentId,
      );
      expect(deleted.isOk, isTrue);
      expect(await db.query('SELECT * FROM owner_files'), isEmpty);
      expect(await db.query('SELECT * FROM attachments'), isEmpty);
    },
  );

  test(
    'owner routes list metadata, read bounded bytes and delete only own file',
    () async {
      final item = await save();
      final listed = await route('GET', '/api/v1/owner-files');
      expect(listed.status, 200);
      final files = (listed.json! as Map)['files']! as List;
      expect(files, hasLength(1));
      expect((files.single as Map)['attachmentId'], item.attachmentId);
      expect((files.single as Map).containsKey('dataBase64'), isFalse);
      final content = await route(
        'GET',
        '/api/v1/owner-files/${item.attachmentId}/content',
      );
      expect(content.status, 200);
      expect(
        utf8.decode(
          base64Decode((content.json! as Map)['dataBase64']! as String),
        ),
        'hello',
      );
      expect(
        (await route(
          'GET',
          '/api/v1/owner-files/${item.attachmentId}/content',
          owner: 'other',
        )).status,
        404,
      );
      expect(
        (await route(
          'DELETE',
          '/api/v1/owner-files/${item.attachmentId}',
          owner: 'other',
        )).status,
        404,
      );
      expect(
        (await route(
          'DELETE',
          '/api/v1/owner-files/${item.attachmentId}',
        )).status,
        200,
      );
      expect(
        (await route(
          'GET',
          '/api/v1/owner-files/${item.attachmentId}/content',
        )).status,
        404,
      );
      expect(
        (await route(
          'GET',
          '/api/v1/owner-files',
          query: {'limit': '51'},
        )).status,
        400,
      );
    },
  );

  test('departure purge removes owner_files rows and saved blobs', () async {
    final item = await save();
    final row = (await db.query('SELECT rel_path FROM attachments')).single;
    final blob = File('${directory.path}/media/${row['rel_path']}');
    expect(await blob.exists(), isTrue);
    final store = SqliteDepartureStore(
      database: db,
      mediaDir: '${directory.path}/media',
    );
    await store.purge('owner', aiDisposition: AiDisposition.delete);
    expect(await db.query('SELECT * FROM owner_files'), isEmpty);
    expect(await db.query('SELECT * FROM attachments'), isEmpty);
    expect(await blob.exists(), isFalse);
    expect(item.attachmentId, isNotEmpty);
  });

  test(
    'a sealing failure after the part rename removes the final blob',
    () async {
      final broken = AttachmentService(
        database: db,
        cipher: _ThrowOnSealCipher(cipher),
        mediaDir: '${directory.path}/media',
        clock: clock,
        newId: () => 'orphan-check-id',
      );
      final initiated = await broken.initiateUpload(
        ownerAccountId: 'owner',
        mime: 'text/plain',
        size: 5,
        kind: 'text',
      );
      expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
      final uploadId = initiated.value['uploadId']! as String;
      final chunk = await broken.uploadChunk(
        ownerAccountId: 'owner',
        uploadId: uploadId,
        index: 0,
        bytes: utf8.encode('hello'),
      );
      expect(chunk.isOk, isTrue);
      await expectLater(
        broken.completeUpload(
          ownerAccountId: 'owner',
          uploadId: uploadId,
          expectedSha256: sha256.convert(utf8.encode('hello')).toString(),
        ),
        throwsStateError,
      );
      expect(await db.query('SELECT * FROM attachments'), isEmpty);
      final ownerDir = Directory('${directory.path}/media/owner');
      expect(
        await ownerDir.list().toList(),
        isEmpty,
        reason: 'no orphan blob or part may survive a post-rename failure',
      );
    },
  );

  test('deleting a saved file does not refund the per-run write budget', () async {
    final first = await save();
    final deleted = await service.delete(
      ownerId: 'owner',
      attachmentId: first.attachmentId,
    );
    expect(deleted.isOk, isTrue);
    final again = await service.save(
      ownerId: 'owner',
      runId: 'run-1',
      idempotencyKey: 'key-after-delete',
      name: 'again.txt',
      mime: 'text/plain',
      content: utf8.encode('x'),
    );
    expect(again.isErr, isTrue);
    expect(again.failureOrNull?.code, FailureCode.rateLimited);
  });

  test('owner-file saving stays available after server-Agent retirement', () {
    final policy = const AgentOwnerFilePolicy();
    expect(policy.maxOwnerFiles, 100);
    expect(policy.maxOwnerBytes, 64 * 1024 * 1024);
  });
}

/// Fails only at the sealing step, i.e. after `_completeUpload` has already
/// renamed the `.part` into the final blob, to exercise post-rename cleanup.
final class _ThrowOnSealCipher implements ColumnCipher {
  _ThrowOnSealCipher(this._inner);
  final ColumnCipher _inner;

  @override
  String encrypt(String plaintext, {required String aad}) =>
      throw StateError('sealing unavailable');

  @override
  Result<String> decrypt(String sealed, {required String aad}) =>
      _inner.decrypt(sealed, aad: aad);
}
