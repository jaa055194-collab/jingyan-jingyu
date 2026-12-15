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
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/lifecycle/chat_history_export_source.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_import_sink.dart';
import 'package:jingyu_host/src/messages/flash_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark_migration.dart';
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
  deleteWatermarkMigration,
  // P2-10：记忆导入需要目标 AI profile 表；旧的非空记忆 fail-closed 用例
  // 在无 AI profile 的库上仍应显式失败（不是缺表导致的 500）。
  aiIdentityMigration,
  // P2-10：人格导入走 persona_cards/persona_history；旧包空人格/非空旧平面 map
  // 的 fail-closed 语义不变。
  ...personaMigrations,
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
    for (final item
        in messages ??
            [
              message('m1', conversation, 1, '第一句'),
              message('m2', conversation, 2, '第二句'),
            ])
      jsonEncode(item.toJson()),
  ];
  if (duplicateMessageIds && lines.isNotEmpty) lines.add(lines.first);
  final files = <String, String>{
    ExportService.personaFile: persona,
    ExportService.memoriesFile: memories,
    ExportService.attachmentsFile: attachments,
    '${ExportService.conversationsPrefix}$conversation.jsonl': lines.join('\n'),
    ExportService.manifestFile: jsonEncode({
      'formatVersion': 1,
      'ownerAccountId': ownerAccountId,
      'counts': <String, int>{},
    }),
  };
  final paths = files.keys.toList()..sort();
  files[ExportService.checksumsFile] = paths
      .map((path) => '${sha256.convert(utf8.encode(files[path]!))}  $path')
      .join('\n');
  return ExportBundle(ownerAccountId: ownerAccountId, files: files);
}

void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;

  Future<void> open() async {
    database = await SqliteDatabase.open(
      path,
      migrations: importTestMigrations(),
    );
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
    return [for (final item in page.messages) item.body['text']! as String];
  }

  Future<int> count(String table, [List<Object?> args = const []]) async =>
      (await database.query(
            'SELECT COUNT(*) AS c FROM $table',
            args,
          )).single['c']!
          as int;

  Future<List<int>> storedSeqs(String conversationId) async => [
    for (final row in await database.query(
      'SELECT seq FROM messages WHERE conversation_id = ? ORDER BY seq',
      [conversationId],
    ))
      row['seq']! as int,
  ];

  Future<int> storedHead(String conversationId) async =>
      (await database.query(
            'SELECT seq FROM message_heads WHERE conversation_id = ?',
            [conversationId],
          )).single['seq']!
          as int;

  Future<int> ownerFloor(String conversationId, String owner) async =>
      (await database.query(
            'SELECT first_visible_seq FROM social_members '
            'WHERE conversation_id = ? AND account_id = ?',
            [conversationId, owner],
          )).single['first_visible_seq']!
          as int;

  /// 重新导出导入副本，返回每行序号：客户端从 floor 起读取时必须是连续的。
  Future<List<int>> reexportSeqs(
    String conversationId, {
    required String owner,
  }) async {
    final source = ChatHistoryExportSource(
      listConversationIds: (_) async => [conversationId],
      firstVisibleSeq: (_, id) => ownerFloor(id, owner),
      readVisibilitySnapshot: (owner, ids) async => {
        for (final id in ids) id: await ownerFloor(id, owner),
      },
      headSeq: storedHead,
      readPage: SqliteMessageStore(database: database, cipher: cipher).since,
    );
    final exported = await ExportService(source: source).export(owner);
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
    final text = exported.value.file('conversations/$conversationId.jsonl')!;
    return [
      for (final line in text.split('\n'))
        if (line.trim().isNotEmpty)
          (jsonDecode(line) as Map<String, Object?>)['seq']! as int,
    ];
  }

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
    expect(
      (await runImport(bundleFor(ownerAccountId: 'u1'), owner: 'u1')).isOk,
      isTrue,
    );
    final second = await runImport(
      bundleFor(ownerAccountId: 'u2'),
      owner: 'u2',
    );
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

  test('可见后缀从 seq 3 开始：导入副本连续编号，重开后可读回并再次导出', () async {
    final result = await runImport(
      bundleFor(
        ownerAccountId: 'u1',
        messages: [
          message('m3', 'c1', 3, '第三句'),
          message('m4', 'c1', 4, '第四句'),
          message('m5', 'c1', 5, '第五句'),
        ],
      ),
      owner: 'u1',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.importedMessages, 3);
    // 导入副本按实际保留行连续重编号：客户端从 floor=1 读取不会遇到格式错误。
    expect(await storedSeqs('c1'), [1, 2, 3]);
    expect(await storedHead('c1'), 3);
    expect(await ownerFloor('c1', 'u1'), 1);

    await database.close();
    await open();
    expect(await texts('c1', owner: 'u1'), ['第三句', '第四句', '第五句']);
    expect(await reexportSeqs('c1', owner: 'u1'), [1, 2, 3]);
  });

  test('中间删除项造成的内部空洞在导入副本里不保留', () async {
    final result = await runImport(
      bundleFor(
        ownerAccountId: 'u1',
        messages: [
          message('m1', 'c1', 1, '第一句'),
          message('m3', 'c1', 3, '第三句'),
        ],
      ),
      owner: 'u1',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(await storedSeqs('c1'), [1, 2]);
    expect(await storedHead('c1'), 2);
    expect(await ownerFloor('c1', 'u1'), 1);
    expect(await texts('c1', owner: 'u1'), ['第一句', '第三句']);
    expect(await reexportSeqs('c1', owner: 'u1'), [1, 2]);
  });

  test('全空会话导入：head=0、可见下界为 1、再次导出为空', () async {
    final result = await runImport(
      bundleFor(ownerAccountId: 'u1', messages: const []),
      owner: 'u1',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.importedConversations, 1);
    expect(result.value.importedMessages, 0);
    expect(await count('social_conversations'), 1);
    expect(await count('messages'), 0);
    expect(await storedHead('c1'), 0);
    expect(await ownerFloor('c1', 'u1'), 1);
    expect(await reexportSeqs('c1', owner: 'u1'), isEmpty);
    expect(await texts('c1', owner: 'u1'), isEmpty);
  });

  test('会话 ID 冲突：改名副本同样按保留行连续编号', () async {
    expect(
      (await runImport(bundleFor(ownerAccountId: 'u1'), owner: 'u1')).isOk,
      isTrue,
    );
    final second = await runImport(
      bundleFor(
        ownerAccountId: 'u2',
        messages: [
          message('m3', 'c1', 3, '第三句'),
          message('m4', 'c1', 4, '第四句'),
        ],
      ),
      owner: 'u2',
    );
    expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
    final conflict = second.value.conflicts.singleWhere(
      (item) => item.kind == 'conversation',
    );
    expect(await storedSeqs(conflict.newId), [1, 2]);
    expect(await ownerFloor(conflict.newId, 'u2'), 1);
    expect(await texts(conflict.newId, owner: 'u2'), ['第三句', '第四句']);
    // 原会话不受影响。
    expect(await storedSeqs('c1'), [1, 2]);
  });

  test('删除水位丢弃的消息不计入导入回执，副本仍连续', () async {
    await database.execute(
      'INSERT INTO owner_delete_tombstones'
      '(owner_id, kind, item_id, scope_key, deleted_at) '
      "VALUES ('u1', 'message', 'm1', 'c1', 0)",
    );
    final result = await runImport(
      bundleFor(
        ownerAccountId: 'u1',
        messages: [
          message('m1', 'c1', 1, '第一句'),
          message('m2', 'c1', 2, '第二句'),
        ],
      ),
      owner: 'u1',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.importedMessages, 1, reason: '回执按实际写入计数');
    expect(await storedSeqs('c1'), [1]);
    expect(await storedHead('c1'), 1);
    expect(await texts('c1', owner: 'u1'), ['第二句']);
  });

  group('P1-04 导入事务生命周期', () {
    ExportBundle defaultBundle() => bundleFor(ownerAccountId: 'u1');

    test('事务在进入回调前失败：begin 有界失败，同一落点随后可用', () async {
      final flaky = _StartupFailingDatabase(database);
      final sink = SqliteImportSink(database: flaky, cipher: cipher);
      await expectLater(
        sink.begin().timeout(const Duration(seconds: 5)),
        throwsA(isA<StateError>()),
      );
      await sink.begin();
      await sink.putConversation('u1', 'c1', [message('m1', 'c1', 1, '第一句')]);
      await sink.commit();
      expect(await count('messages'), 1);
    });

    test('导入请求有界失败，同一进程第二次导入成功', () async {
      final flaky = _StartupFailingDatabase(database);
      final sink = SqliteImportSink(database: flaky, cipher: cipher);
      final first = await ImportService()
          .import(
            bundle: defaultBundle(),
            mode: ImportMode.personaAndConversations,
            ownerAccountId: 'u1',
            sink: sink,
          )
          .timeout(const Duration(seconds: 5));
      expect(first.isErr, isTrue);
      expect(first.failureOrNull!.code, FailureCode.unavailable);
      expect(await count('social_conversations'), 0);

      final second = await ImportService().import(
        bundle: defaultBundle(),
        mode: ImportMode.personaAndConversations,
        ownerAccountId: 'u1',
        sink: sink,
      );
      expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
      expect(second.value.importedMessages, 2);
      expect(await count('messages'), 2);
    });

    test('提交失败：整体回滚、状态复位，随后可再次导入', () async {
      final flaky = _CommitFailingDatabase(database);
      final sink = SqliteImportSink(database: flaky, cipher: cipher);
      final failed = await ImportService()
          .import(
            bundle: defaultBundle(),
            mode: ImportMode.personaAndConversations,
            ownerAccountId: 'u1',
            sink: sink,
          )
          .timeout(const Duration(seconds: 5));
      expect(failed.isErr, isTrue);
      expect(failed.failureOrNull!.code, FailureCode.internal);
      expect(await count('social_conversations'), 0);
      expect(await count('messages'), 0);
      expect(await count('message_heads'), 0);

      final retried = await ImportService().import(
        bundle: defaultBundle(),
        mode: ImportMode.personaAndConversations,
        ownerAccountId: 'u1',
        sink: sink,
      );
      expect(retried.isOk, isTrue, reason: '${retried.failureOrNull}');
      expect(await count('messages'), 2);
    });

    test('显式回滚释放事务且不留下部分写入', () async {
      final sink = SqliteImportSink(database: database, cipher: cipher);
      await sink.begin();
      await sink.putConversation('u1', 'c1', [message('m1', 'c1', 1, '第一句')]);
      await sink.rollback();
      expect(await count('social_conversations'), 0);
      expect(await count('messages'), 0);

      await sink.begin();
      await sink.putConversation('u1', 'c1', [message('m1', 'c1', 1, '第一句')]);
      await sink.commit();
      expect(await count('messages'), 1);
    });

    test('并发导入：第二个 begin 被拒绝，回滚后可重新开启', () async {
      final sink = SqliteImportSink(database: database, cipher: cipher);
      await sink.begin();
      await expectLater(sink.begin(), throwsA(isA<StateError>()));
      await sink.rollback();
      await sink.begin();
      await sink.commit();
      expect(await count('messages'), 0);
    });
  });
}

/// 事务在进入回调之前就失败（数据库已关闭 / BEGIN IMMEDIATE 抛错）的替身。
class _StartupFailingDatabase implements Database {
  _StartupFailingDatabase(this.inner);

  final Database inner;
  var failures = 1;

  @override
  Future<T> transaction<T>(Future<T> Function(Tx tx) body) {
    if (failures > 0) {
      failures--;
      return Future<T>.error(StateError('Database is closed'));
    }
    return inner.transaction(body);
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) => inner.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) =>
      inner.execute(sql, args);

  @override
  Future<int> schemaVersion() => inner.schemaVersion();

  @override
  Future<String> integrityCheck() => inner.integrityCheck();
}

/// 提交阶段失败的替身：回调正常返回，但 COMMIT 失败并回滚。
class _CommitFailingDatabase implements Database {
  _CommitFailingDatabase(this.inner);

  final Database inner;
  var failures = 1;

  @override
  Future<T> transaction<T>(Future<T> Function(Tx tx) body) async {
    await inner.execute('BEGIN IMMEDIATE');
    final value = await body(_DelegatingTx(inner));
    if (failures > 0) {
      failures--;
      await inner.execute('ROLLBACK');
      throw StateError('commit failed');
    }
    await inner.execute('COMMIT');
    return value;
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) => inner.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) =>
      inner.execute(sql, args);

  @override
  Future<int> schemaVersion() => inner.schemaVersion();

  @override
  Future<String> integrityCheck() => inner.integrityCheck();
}

class _DelegatingTx implements Tx {
  _DelegatingTx(this.inner);

  final Database inner;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) => inner.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) =>
      inner.execute(sql, args);
}
