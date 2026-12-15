/// P2-10 C4：附件域导出/导入（索引 + 预算内内联 blob + 引用重建）。
///
/// 覆盖：小附件带 blob/抽取正文/摘要完整往返（干净宿主、明文/密文、blob 字节、
/// 消息 attachmentId 引用与会话引用、重启读回）；超预算时 manifest/预检显式
/// 排除、缺字节导入 fail-closed；导入中途失败回滚清理已写 blob；会话冲突时
/// 附件 conversationId 引用重建到新会话。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:jingyu_host/src/lifecycle/owner_data_export_source.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_import_sink.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

Map<String, Object?> _object(Object? value) => (value as Map).cast<String, Object?>();

List<Migration> _migrations() => [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...socialMigrations,
  privateConversationMigration,
  aiIdentityMigration,
  ...memoryMigrations,
  ...personaMigrations,
];

Future<SqliteDatabase> _open(String path) =>
    SqliteDatabase.open(path, migrations: _migrations());

Future<void> _seedHuman(Database db, String id) => db.execute(
  '''INSERT INTO account
     (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until)
     VALUES (?, ?, 'human', 0, 0, 'seeded-hash', 0, 0)''',
  [id, id],
);

Future<void> _seedOwnerAi(
  Database db, {
  required String owner,
  required String aiAccount,
  required String profile,
}) async {
  await db.execute(
    '''INSERT INTO account
       (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until)
       VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
    [aiAccount, aiAccount],
  );
  await db.execute('INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)', [
    aiAccount,
    owner,
  ]);
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

Future<void> _seedAttachment(
  Database db,
  ColumnCipher cipher,
  String mediaDir, {
  required String owner,
  required String id,
  required String conversationId,
  required List<int> bytes,
  String mime = 'text/plain',
  String kind = 'file',
  String? extracted,
}) async {
  final digest = sha256.convert(bytes).toString();
  final dir = Directory('$mediaDir/$owner');
  await dir.create(recursive: true);
  await File('$mediaDir/$owner/$id').writeAsBytes(bytes, flush: true);
  final sealed = extracted == null
      ? null
      : cipher.encrypt(extracted, aad: 'attachments:text:$id');
  await db.execute(
    '''INSERT INTO attachments
       (id, owner_account_id, conversation_id, kind, mime, size, sha256, rel_path,
        width, height, duration_ms, extracted_text, extraction_status, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?, ?)''',
    [
      id,
      owner,
      conversationId,
      kind,
      mime,
      bytes.length,
      digest,
      '$owner/$id',
      sealed,
      extracted == null ? 'unsupported' : 'extracted',
      '2026-01-03T00:00:00.000Z',
    ],
  );
}

ExportMessage _attachmentMessage(String attachmentId) => ExportMessage(
  messageId: 'm-att-1',
  conversationId: 'c1',
  seq: 1,
  senderId: 'owner-src',
  kind: 'file',
  body: {'attachmentId': attachmentId, 'name': 'notes.txt'},
  sentAt: DateTime.utc(2026, 1, 3),
);

String _sums(Map<String, String> files) {
  final paths = files.keys.where((path) => path != 'SHA256SUMS').toList()
    ..sort();
  return paths
      .map((path) => '${sha256.convert(utf8.encode(files[path]!))}  $path')
      .join('\n');
}

ExportBundle _resign(ExportBundle bundle, Map<String, String> files) =>
    ExportBundle(
      ownerAccountId: bundle.ownerAccountId,
      files: {...files, 'SHA256SUMS': _sums(files)},
    );

void main() {
  late Directory dir;
  late String srcMedia;
  late String dstMedia;
  late String srcPath;
  late String dstPath;
  late SqliteDatabase srcDb;
  late SqliteDatabase dstDb;
  final srcCipher = AesGcmColumnCipher.dartBackend(
    List<int>.generate(32, (i) => i),
  );
  final dstCipher = AesGcmColumnCipher.dartBackend(
    List<int>.generate(32, (i) => i + 1),
  );
  final clock = FakeClock(DateTime.utc(2026, 12, 5));
  final attachmentBytes = utf8.encode('hello attachment 附件字节');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-attachment-export-');
    srcMedia = '${dir.path}/src-media';
    dstMedia = '${dir.path}/dst-media';
    srcPath = '${dir.path}/src.sqlite';
    dstPath = '${dir.path}/dst.sqlite';
    await Directory(srcMedia).create(recursive: true);
    await Directory(dstMedia).create(recursive: true);
    srcDb = await _open(srcPath);
    dstDb = await _open(dstPath);
    await _seedHuman(srcDb, 'owner-src');
    await _seedOwnerAi(
      srcDb,
      owner: 'owner-src',
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    await _seedAttachment(
      srcDb,
      srcCipher,
      srcMedia,
      owner: 'owner-src',
      id: 'att-1',
      conversationId: 'c1',
      bytes: attachmentBytes,
      extracted: '抽取正文 hello',
    );
    // 别人的附件不得出现在 owner-src 的导出里。
    await _seedAttachment(
      srcDb,
      srcCipher,
      srcMedia,
      owner: 'other-owner',
      id: 'att-other',
      conversationId: 'other-conv',
      bytes: utf8.encode('别人的附件'),
    );
  });

  tearDown(() async {
    await srcDb.close();
    try {
      await dstDb.close();
    } catch (_) {
      // 重开测试已关闭过句柄。
    }
    await dir.delete(recursive: true);
  });

  InMemoryExportSource sourceChat() => InMemoryExportSource()
    ..addConversation(
      ExportConversation(
        conversationId: 'c1',
        messages: [_attachmentMessage('att-1')],
      ),
    );

  OwnerDataExportSource ownerSource({
    InMemoryExportSource? chat,
    String? mediaDir,
  }) => OwnerDataExportSource(
    chat: chat ?? sourceChat(),
    database: srcDb,
    cipher: srcCipher,
    mediaDir: mediaDir ?? srcMedia,
  );

  Future<void> seedTarget({bool existingConversation = false}) async {
    await _seedHuman(dstDb, 'owner-dst');
    if (existingConversation) {
      await dstDb.execute(
        '''INSERT INTO social_conversations
           (id, owner_account_id, name, history_visibility, created_at)
           VALUES ('c1', 'owner-dst', '目标已有会话', 'all', 0)''',
      );
      await dstDb.execute(
        '''INSERT INTO social_members (conversation_id, account_id, joined_at, first_visible_seq)
           VALUES ('c1', 'owner-dst', 0, 1)''',
      );
    }
  }

  test('导出：owner 附件索引 + 预算内内联 blob/摘要/抽取正文，不含他人附件', () async {
    final bundle = (await ExportService(
      source: ownerSource(),
      clock: clock,
      maxImportRequestBytes: 1 << 20,
    ).export('owner-src')).value;
    final attachments = _object(
      jsonDecode(bundle.file('attachments.json')!),
    )['attachments']! as List;
    expect(attachments, hasLength(1));
    final entry = _object(attachments.single);
    expect(entry['attachmentId'], 'att-1');
    expect(entry['conversationId'], 'c1');
    expect(entry['mime'], 'text/plain');
    expect(entry['size'], attachmentBytes.length);
    expect(entry['sha256'], sha256.convert(attachmentBytes).toString());
    expect(entry['bytesIncluded'], isTrue);
    expect(base64Decode(entry['blobBase64']! as String), attachmentBytes);
    expect(entry['extractedText'], '抽取正文 hello');
    expect(entry['extractionStatus'], 'extracted');
    expect(bundle.allText(), isNot(contains('别人的附件')));

    final manifest = bundle.manifest();
    expect((manifest['counts']! as Map)['attachments'], 1);
    expect((manifest['excluded']! as Map)['attachmentBytes'], 0);
    final domains = {
      for (final domain
          in (manifest['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(domains['attachments']!['state'], 'included');
    expect(domains['attachments']!['bytesExcluded'], 0);
    expect(domains['attachments']!['partial'], isNull);
    final coverage = _object(manifest['coverage']);
    expect(coverage['includedDomains'], contains('attachments'));
    expect(coverage['partialDomains'], isEmpty);

    final preflight = (await ExportService(
      source: ownerSource(),
      clock: clock,
      maxImportRequestBytes: 1 << 20,
    ).preflightExport('owner-src')).value;
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['attachments']!['state'], 'included');
    expect(byId['attachments']!['counts'], {
      'count': 1,
      'bytes': attachmentBytes.length,
    });
  });

  test('干净宿主完整往返：blob/摘要/抽取正文/消息引用/会话引用；重启读回', () async {
    final bundle = (await ExportService(
      source: ownerSource(),
      clock: clock,
      maxImportRequestBytes: 1 << 20,
    ).export('owner-src')).value;
    await seedTarget();
    final sink = SqliteImportSink(
      database: dstDb,
      cipher: dstCipher,
      mediaDir: dstMedia,
    );
    final preflight = (await ImportService().preflight(
      bundle: bundle,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isTrue);
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['attachments']!['action'], 'import');
    expect(byId['attachments']!['counts'], {'count': 1, 'bytesMissing': 0});

    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(report.importedAttachments, 1);
    expect(report.importedConversations, 1);
    expect(report.importedMessages, 1);

    Future<void> verify() async {
      final service = AttachmentService(
        database: dstDb,
        cipher: dstCipher,
        mediaDir: dstMedia,
        clock: clock,
      );
      final rows = await dstDb.query('SELECT * FROM attachments');
      expect(rows, hasLength(1));
      final row = rows.single;
      expect(row['id'], 'att-1');
      expect(row['owner_account_id'], 'owner-dst');
      expect(row['conversation_id'], 'c1');
      expect(row['rel_path'], 'owner-dst/att-1');
      expect(row['size'], attachmentBytes.length);
      expect(row['sha256'], sha256.convert(attachmentBytes).toString());
      expect(row['extraction_status'], 'extracted');
      final sealedText = row['extracted_text']! as String;
      final openedText = dstCipher.decrypt(
        sealedText,
        aad: 'attachments:text:att-1',
      );
      expect(openedText.value, '抽取正文 hello');

      final blob = File('$dstMedia/owner-dst/att-1');
      expect(await blob.exists(), isTrue);
      final bytes = await blob.readAsBytes();
      expect(bytes, attachmentBytes);
      expect(sha256.convert(bytes).toString(), row['sha256']);

      // 消息仍以 attachmentId 引用附件；附件与会话的引用一致（可发送校验）。
      final messages = await dstDb.query(
        'SELECT message_id, conversation_id, body FROM messages',
      );
      expect(messages, hasLength(1));
      final message = messages.single;
      expect(message['conversation_id'], 'c1');
      final plain = dstCipher.decrypt(
        message['body']! as String,
        aad: 'messages:body:${message['message_id']}',
      );
      expect(_object(jsonDecode(plain.value))['attachmentId'], 'att-1');

      final sendable = await service.assertSendable(
        ownerAccountId: 'owner-dst',
        attachmentId: 'att-1',
        conversationId: 'c1',
      );
      expect(sendable.isOk, isTrue, reason: '${sendable.failureOrNull}');
      final metadata = await service.getAttachment(
        accountId: 'owner-dst',
        attachmentId: 'att-1',
        includeExtractedText: true,
      );
      expect(metadata.isOk, isTrue, reason: '${metadata.failureOrNull}');
      expect(metadata.value['sha256'], row['sha256']);
      expect(metadata.value['extractedText'], '抽取正文 hello');
    }

    await verify();
    await dstDb.close();
    dstDb = await _open(dstPath);
    await verify();
  });

  test('超预算：blob 排除在 manifest/预检明示；缺字节导入 fail-closed 且零写入', () async {
    // 一个小附件（可内联）+ 一个大附件（放不进剩余预算）。
    await _seedAttachment(
      srcDb,
      srcCipher,
      srcMedia,
      owner: 'owner-src',
      id: 'att-big',
      conversationId: 'c1',
      bytes: List<int>.filled(5000, 66),
      mime: 'application/octet-stream',
    );
    final unbounded = (await ExportService(
      source: ownerSource(),
      clock: clock,
    ).export('owner-src')).value;
    final fullBytes = utf8.encode(
      jsonEncode({'mode': 'personaAndConversations', 'files': unbounded.files}),
    ).length;
    // 预算足够容纳索引/聊天/人格/记忆/小附件，但放不下大附件的 base64（约 6.7 KiB）。
    final limit = fullBytes - 2000;
    final tight = ExportService(
      source: ownerSource(),
      clock: clock,
      maxImportRequestBytes: limit,
    );
    final bundle = (await tight.export('owner-src')).value;
    final attachments = _object(
      jsonDecode(bundle.file('attachments.json')!),
    )['attachments']! as List;
    expect(attachments, hasLength(2));
    final byAttachment = {
      for (final item in attachments)
        _object(item)['attachmentId'] as String: _object(item),
    };
    expect(byAttachment['att-1']!['bytesIncluded'], isTrue);
    expect(byAttachment['att-1']!.containsKey('blobBase64'), isTrue);
    final excluded = byAttachment['att-big']!;
    expect(excluded['bytesIncluded'], isFalse);
    expect(excluded.containsKey('blobBase64'), isFalse);
    final manifest = bundle.manifest();
    expect((manifest['counts']! as Map)['attachments'], 2);
    expect((manifest['excluded']! as Map)['attachmentBytes'], 1);
    final domains = {
      for (final domain
          in (manifest['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(domains['attachments']!['state'], 'included');
    expect(domains['attachments']!['partial'], isTrue);
    expect(domains['attachments']!['bytesExcluded'], 1);
    final coverage = _object(manifest['coverage']);
    expect(coverage['partialDomains'], ['attachments']);
    expect(coverage['supportedDomainsComplete'], isFalse);
    expect(coverage['completeAccountExport'], isFalse);
    expect(
      utf8
          .encode(
            jsonEncode({
              'mode': 'personaAndConversations',
              'files': bundle.files,
            }),
          )
          .length,
      lessThanOrEqualTo(limit),
    );

    await seedTarget();
    final sink = SqliteImportSink(
      database: dstDb,
      cipher: dstCipher,
      mediaDir: dstMedia,
    );
    final preflight = (await ImportService().preflight(
      bundle: bundle,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isFalse);
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['attachments']!['action'], 'blocked');
    expect(byId['attachments']!['counts'], {'count': 2, 'bytesMissing': 1});
    expect(
      (preflight['blockers']! as List)
          .cast<Map<String, Object?>>()
          .map((blocker) => '${blocker['domain']}:${blocker['code']}'),
      contains('attachments:missingAttachmentBytes'),
    );

    final result = await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await dstDb.query('SELECT * FROM attachments'), isEmpty);
    expect(await dstDb.query('SELECT * FROM messages'), isEmpty);
    expect(await dstDb.query('SELECT * FROM social_conversations'), isEmpty);
    final ownerDir = Directory('$dstMedia/owner-dst');
    expect(
      await ownerDir.exists()
          ? await ownerDir.list().toList()
          : const <FileSystemEntity>[],
      isEmpty,
      reason: '缺字节 fail-closed 不得残留 blob',
    );
  });

  test('导入中途失败：回滚删除已写 blob、不留下行或部分写入', () async {
    await _seedAttachment(
      srcDb,
      srcCipher,
      srcMedia,
      owner: 'owner-src',
      id: 'att-2',
      conversationId: 'c1',
      bytes: utf8.encode('second attachment'),
      extracted: '第二段正文',
    );
    final chat = sourceChat()
      ..addConversation(
        ExportConversation(
          conversationId: 'c2',
          messages: [
            ExportMessage(
              messageId: 'm-att-2',
              conversationId: 'c2',
              seq: 1,
              senderId: 'owner-src',
              kind: 'file',
              body: {'attachmentId': 'att-2'},
              sentAt: DateTime.utc(2026, 1, 3),
            ),
          ],
        ),
      );
    final good = (await ExportService(
      source: ownerSource(chat: chat),
      clock: clock,
    ).export('owner-src')).value;
    // 破坏第二个附件的 blob 摘要（校验和重签，确保是落点校验而非防篡改拦截）。
    final attachments = _object(jsonDecode(good.file('attachments.json')!));
    final entries = List<Object?>.of(attachments['attachments']! as List);
    final second = Map<String, Object?>.of(
      (entries[1]! as Map).cast<String, Object?>(),
    );
    second['blobBase64'] = base64Encode(utf8.encode('tampered bytes'));
    entries[1] = second;
    final files = {
      ...good.files,
      'attachments.json': jsonEncode({'attachments': entries}),
    };
    final corrupted = _resign(good, files);

    await seedTarget();
    final sink = SqliteImportSink(
      database: dstDb,
      cipher: dstCipher,
      mediaDir: dstMedia,
    );
    final result = await ImportService().import(
      bundle: corrupted,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await dstDb.query('SELECT * FROM attachments'), isEmpty);
    expect(await dstDb.query('SELECT * FROM messages'), isEmpty);
    expect(await dstDb.query('SELECT * FROM social_conversations'), isEmpty);
    final ownerDir = Directory('$dstMedia/owner-dst');
    expect(
      await ownerDir.exists()
          ? await ownerDir.list().toList()
          : const <FileSystemEntity>[],
      isEmpty,
      reason: '回滚必须删除本次已写的 blob',
    );

    // 同一落点随后仍可正常导入好包（事务与 blob 跟踪状态已复位）。
    final retry = (await ImportService().import(
      bundle: good,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(retry.importedAttachments, 2);
    expect(await dstDb.query('SELECT * FROM attachments'), hasLength(2));
    expect(await File('$dstMedia/owner-dst/att-1').exists(), isTrue);
    expect(await File('$dstMedia/owner-dst/att-2').exists(), isTrue);
  });

  test('会话冲突改名：附件 conversationId 引用重建到新会话', () async {
    final bundle = (await ExportService(
      source: ownerSource(),
      clock: clock,
      maxImportRequestBytes: 1 << 20,
    ).export('owner-src')).value;
    await seedTarget(existingConversation: true);
    final sink = SqliteImportSink(
      database: dstDb,
      cipher: dstCipher,
      mediaDir: dstMedia,
    );
    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    final conflict = report.conflicts.singleWhere(
      (item) => item.kind == 'conversation',
    );
    expect(conflict.oldId, 'c1');
    expect(conflict.newId, isNot('c1'));
    final newConversationId = conflict.newId;

    final attachments = await dstDb.query('SELECT * FROM attachments');
    expect(attachments, hasLength(1));
    expect(attachments.single['conversation_id'], newConversationId);
    final messages = await dstDb.query(
      'SELECT conversation_id FROM messages',
    );
    expect(messages.single['conversation_id'], newConversationId);
    final sendable = await AttachmentService(
      database: dstDb,
      cipher: dstCipher,
      mediaDir: dstMedia,
      clock: clock,
    ).assertSendable(
      ownerAccountId: 'owner-dst',
      attachmentId: 'att-1',
      conversationId: newConversationId,
    );
    expect(sendable.isOk, isTrue, reason: '${sendable.failureOrNull}');
    // 原有会话仍在、未被覆写。
    final existing = await dstDb.query(
      'SELECT name FROM social_conversations WHERE id = ?',
      ['c1'],
    );
    expect(existing.single['name'], '目标已有会话');
  });
}
