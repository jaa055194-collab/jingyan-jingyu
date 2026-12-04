/// A-02 快速单元回归：SQLite ImportSink 真实落库/重开读回/owner 隔离/回滚。
///
/// 默认装配的端到端证据在 `lifecycle_import_sqlite_test.dart`（需要启动完整
/// 宿主）；本文件用真实 SQLite + 生产列加密直接验证落点契约，避免宿主启动
/// 成本，并覆盖"重开后按 owner 读回"。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_import_sink.dart';
import 'package:jingyu_host/src/messages/flash_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

List<Migration> importTestMigrations() => [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  flashPhotoMigration,
  ...socialMigrations,
  privateConversationMigration,
];

ExportMessage message(String id, String conv, int seq, String text) =>
    ExportMessage(
      messageId: id,
      conversationId: conv,
      seq: seq,
      senderId: 'u1',
      kind: 'text',
      body: {'text': text},
      sentAt: DateTime.utc(2026, 5, 1, 8, seq),
    );

/// 构造合法的 v1 导出包（SHA256SUMS 覆盖全部文件）。
ExportBundle bundleFor({
  required String ownerAccountId,
  String conversationId = 'c1',
  List<ExportMessage>? messages,
  String persona = '{}',
  String memories = '{"memories":[],"excludedT2Count":0}',
  String attachments = '{"attachments":[]}',
  bool duplicateMessageIds = false,
}) {
  final conversation = conversationId;
  final lines = [
    for (final item in messages ??
        [message('m1', conversation, 1, '第一句'), message('m2', conversation, 2, '第二句')])
      jsonEncode(item.toJson()),
  ];
  if (duplicateMessageIds && lines.isNotEmpty) lines.add(lines.first);
  final files = <String, String>{
    ExportService.personaFile: persona,
    ExportService.memoriesFile: memories,
    ExportService.attachmentsFile: attachments,
    '${ExportService.conversationsPrefix}$conversation.jsonl':
        lines.join('\n'),
    ExportService.manifestFile: jsonEncode({
      'formatVersion': 1,
      'ownerAccountId': ownerAccountId,
      'counts': <String, int>{},
    }),
  };
  final paths = files.keys.toList()..sort();
  files[ExportService.checksumsFile] = paths
      .map(
        (path) =>
            '${sha256.convert(utf8.encode(files[path]!))}  $path',
      )
      .join('\n');
  return ExportBundle(ownerAccountId: ownerAccountId, files: files);
}

void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;

  Future<void> open() async {
    database = await SqliteDatabase.open(path, migrations: importTestMigrations());
    cipher = AesGcmColumnCipher.dartBackend(List<int>.generate(32, (i) => i));
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-import-sink-');
    path = '${dir.path}/host.sqlite';
    await open();
  });
  tearDown(() async {
    await database.close();
    await dir.delete(recursive: true);
  });

  Future<Result<ImportReport>> runImport(
    ExportBundle bundle, {
    required String owner,
  }) => ImportService().import(
    bundle: bundle,
    mode: ImportMode.personaAndConversations,
    ownerAccountId: owner,
    sink: SqliteImportSink(database: database, cipher: cipher),
  );

  Future<List<String>> texts(
    String conversationId, {
    required String owner,
  }) async {
    final store = SqliteMessageStore(database: database, cipher: cipher);
    final page = (await store.since(
      conversationId: conversationId,
      afterSeq: 0,
    )).value;
    return [
      for (final item in page.messages) item.body['text']! as String,
    ];
  }

  Future<int> count(String table, [List<Object?> args = const []]) async =>
      (await database.query(
        'SELECT COUNT(*) AS c FROM $table',
        args,
      )).single['c']! as int;

  test('导入真实落库：关闭重开后按 owner 读回生产密文消息', () async {
    final result = await runImport(
      bundleFor(ownerAccountId: 'u1'),
      owner: 'u1',
    );
    expect(result.isErr, isFalse);
    final report = result.value;
    expect(report.importedConversations, 1);
    expect(report.importedMessages, 2);
    expect(report.importedPersona, 0);
    expect(report.importedMemories, 0);
    expect(report.importedAttachments, 0);

    // 消息正文是生产 AES-GCM 密文，不是明文。
    final bodies = await database.query(
      'SELECT body FROM messages WHERE conversation_id = ?',
      ['c1'],
    );
    expect(bodies, hasLength(2));
    for (final row in bodies) {
      expect(row['body']! as String, startsWith('v1:'));
    }

    // 导出包 v1 不含会话类型，统一按 'joined' 隐私语义恢复：owner 可见导入
    // 历史，未来加入的成员不可见（AC-01）。
    final conversation = await database.query(
      'SELECT history_visibility FROM social_conversations WHERE id = ?',
      ['c1'],
    );
    expect(conversation.single['history_visibility'], 'joined');
    final ownerMembership = await database.query(
      'SELECT first_visible_seq FROM social_members '
      'WHERE conversation_id = ? AND account_id = ?',
      ['c1', 'u1'],
    );
    expect(ownerMembership.single['first_visible_seq'], 1);

    // 重开数据库后仍可读回。
    await database.close();
    await open();
    expect(await texts('c1', owner: 'u1'), ['第一句', '第二句']);
  });

  test('owner 隔离：不同 owner 导入同一包互不覆盖', () async {
    expect((await runImport(bundleFor(ownerAccountId: 'u1'), owner: 'u1')).isOk, isTrue);
    final second = await runImport(bundleFor(ownerAccountId: 'u2'), owner: 'u2');
    expect(second.isOk, isTrue);
    final conflict = second.value.conflicts.singleWhere(
      (item) => item.kind == 'conversation',
    );
    expect(conflict.oldId, 'c1');
    expect(conflict.newId, isNot('c1'));

    expect(await texts('c1', owner: 'u1'), ['第一句', '第二句']);
    expect(await texts(conflict.newId, owner: 'u2'), ['第一句', '第二句']);
    final rows = await database.query(
      'SELECT id, owner_account_id FROM social_conversations ORDER BY id',
    );
    expect(rows, hasLength(2));
    expect(
      rows.map((row) => row['owner_account_id']),
      containsAll(<String>['u1', 'u2']),
    );
  });

  test('写入失败整体回滚：不留下会话/消息/成员', () async {
    final result = await runImport(
      bundleFor(ownerAccountId: 'u1', duplicateMessageIds: true),
      owner: 'u1',
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.internal);
    expect(await count('social_conversations'), 0);
    expect(await count('social_members'), 0);
    expect(await count('messages'), 0);
    expect(await count('message_heads'), 0);
  });

  for (final (name, bundle) in [
    (
      '非空人格 fail-closed',
      bundleFor(ownerAccountId: 'u1', persona: '{"name":"导入人格"}'),
    ),
    (
      '非空记忆 fail-closed',
      bundleFor(
        ownerAccountId: 'u1',
        memories:
            '{"memories":[{"memoryId":"m1","tier":"T0","text":"记忆正文"}],"excludedT2Count":0}',
      ),
    ),
    (
      '非空附件 fail-closed（无 blob 可校验）',
      bundleFor(
        ownerAccountId: 'u1',
        attachments:
            '{"attachments":[{"attachmentId":"a1","name":"cat.png","sha256":"deadbeef"}]}',
      ),
    ),
  ]) {
    test(name, () async {
      final result = await runImport(bundle, owner: 'u1');
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      expect(await count('social_conversations'), 0);
      expect(await count('messages'), 0);
    });
  }
}
