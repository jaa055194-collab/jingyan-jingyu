/// P2-10 C2：记忆域导出/导入（真实 SQLite + 生产列加密）。
///
/// 覆盖：owner 记忆快照导出（T2 只计数不导明文）；干净宿主导入后重映射
/// owner/AI profile/scope/账户引用与来源消息引用；跨宿主重加密；重开后读回；
/// 目标无唯一 AI profile 时预检 blocker + 导入 fail-closed；多源 AI profile 拒绝；
/// id 冲突重建。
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
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

Map<String, Object?> _object(Object? value) =>
    (value as Map).cast<String, Object?>();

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
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [aiAccount, owner],
  );
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

Future<void> _seedMessage(
  Database db,
  String id,
  String conversationId,
  int seq,
) => db.execute(
  '''INSERT INTO messages
         (message_id, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at)
         VALUES (?, ?, ?, 'owner-src', ?, 'text', 'seed', '2026-01-01T00:00:00.000Z')''',
  [id, conversationId, seq, 'seed-$seq'],
);

Future<void> _seedMemory(
  Database db,
  ColumnCipher cipher, {
  required String owner,
  required String profile,
  required String id,
  required String tier,
  required String scope,
  required String text,
  String status = 'active',
  String evidence = 'userStated',
  String? about,
  String sourceAccount = 'owner-src',
  List<String> sources = const [],
}) async {
  final aad = jsonEncode([owner, profile, scope, id]);
  await db.execute(
    '''INSERT INTO encrypted_memory
       (id, owning_operator_id, ai_profile_id, source_account_id, about_account_id,
        scope_key, tier, status, evidence, encrypted_body, created_at, capture_key)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)''',
    [
      id,
      owner,
      profile,
      sourceAccount,
      about,
      scope,
      tier,
      status,
      evidence,
      cipher.encrypt(text, aad: aad),
      '2026-01-02T00:00:00.000Z',
    ],
  );
  for (final source in sources) {
    await db.execute('INSERT INTO memory_source_messages VALUES (?, ?)', [
      id,
      source,
    ]);
  }
}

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

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-memory-export-');
    srcPath = '${dir.path}/src.sqlite';
    dstPath = '${dir.path}/dst.sqlite';
    srcDb = await _open(srcPath);
    dstDb = await _open(dstPath);
    // 源宿主：owner-src + 唯一 AI。
    await _seedHuman(srcDb, 'owner-src');
    await _seedOwnerAi(
      srcDb,
      owner: 'owner-src',
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    // 另一个账号的数据不得出现在 owner-src 的导出里。
    await _seedHuman(srcDb, 'other-owner');
    await _seedOwnerAi(
      srcDb,
      owner: 'other-owner',
      aiAccount: 'ai-other',
      profile: 'profile-other',
    );
    await _seedMessage(srcDb, 'm-src-1', 'room-src', 1);
    // 源宿主存在、但目标宿主不会有的来源消息（模拟跨宿主缺失引用）。
    await _seedMessage(srcDb, 'm-missing', 'room-src', 2);
    await _seedMemory(
      srcDb,
      srcCipher,
      owner: 'owner-src',
      profile: 'profile-src',
      id: 'mem-private',
      tier: 't0',
      scope: 'private:profile-src:owner-src',
      text: '喜欢喝咖啡（私有记忆）',
      about: 'owner-src',
      sources: ['m-src-1'],
    );
    await _seedMemory(
      srcDb,
      srcCipher,
      owner: 'owner-src',
      profile: 'profile-src',
      id: 'mem-group',
      tier: 't1',
      scope: 'group:profile-src:room-src',
      text: '群里提过下周搬家',
      status: 'pending',
      evidence: 'inferred',
      about: 'owner-src',
      sources: ['m-src-1', 'm-missing'],
    );
    await _seedMemory(
      srcDb,
      srcCipher,
      owner: 'owner-src',
      profile: 'profile-src',
      id: 'mem-t2',
      tier: 't2',
      scope: 'private:profile-src:owner-src',
      text: 'T2-SECRET-私密正文',
      about: 'owner-src',
    );
    await _seedMemory(
      srcDb,
      srcCipher,
      owner: 'other-owner',
      profile: 'profile-other',
      id: 'mem-other',
      tier: 't0',
      scope: 'private:profile-other:other-owner',
      text: '别人的记忆',
      about: 'other-owner',
      sourceAccount: 'other-owner',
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

  Future<ExportBundle> exportMemories() async => (await ExportService(
    source: OwnerDataExportSource(
      chat: InMemoryExportSource(),
      database: srcDb,
      cipher: srcCipher,
    ),
    clock: clock,
  ).export('owner-src')).value;

  test('导出：只含 owner 的 T0/T1 正文，T2 只计数、不出明文', () async {
    final bundle = await exportMemories();
    final memories = _object(jsonDecode(bundle.file('memories.json')!));
    expect(memories['excludedT2Count'], 1);
    final entries = (memories['memories']! as List)
        .cast<Map<String, Object?>>();
    expect(entries.map((entry) => entry['memoryId']), [
      'mem-private',
      'mem-group',
    ]);
    final private = entries.first;
    expect(private['memoryId'], 'mem-private');
    expect(private['tier'], 'T0');
    expect(private['text'], '喜欢喝咖啡（私有记忆）');
    expect(private['status'], 'active');
    expect(private['evidence'], 'userStated');
    expect(private['owningOperatorId'], 'owner-src');
    expect(private['aiProfileId'], 'profile-src');
    expect(private['aiAccountId'], 'ai-src');
    expect(private['sourceAccountId'], 'owner-src');
    expect(private['aboutAccountId'], 'owner-src');
    expect(private['scope'], 'private:profile-src:owner-src');
    expect(private['sourceMessageIds'], ['m-src-1']);
    expect(private['createdAt'], '2026-01-02T00:00:00.000Z');
    final group = entries.last;
    expect(group['tier'], 'T1');
    expect(group['status'], 'pending');
    expect(group['evidence'], 'inferred');
    // 来源引用按 id 排序导出（跨宿主裁剪只发生在导入侧）。
    expect(group['sourceMessageIds'], ['m-missing', 'm-src-1']);

    expect(bundle.allText(), isNot(contains('T2-SECRET-私密正文')));
    expect(bundle.allText(), isNot(contains('别人的记忆')));
    final manifest = bundle.manifest();
    expect((manifest['counts']! as Map)['memories'], 2);
    expect((manifest['excluded']! as Map)['t2Memories'], 1);
    final domains = {
      for (final domain
          in (manifest['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(domains['memories']!['state'], 'included');
    expect(domains['memories']!['count'], 2);
  });

  test('导出预检：记忆计数不含 T2', () async {
    final preflight = (await ExportService(
      source: OwnerDataExportSource(
        chat: InMemoryExportSource(),
        database: srcDb,
        cipher: srcCipher,
      ),
      clock: clock,
    ).preflightExport('owner-src')).value;
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['memories']!['state'], 'included');
    expect(byId['memories']!['counts'], {'count': 2, 'excludedT2': 1});
    expect(preflight['includedDomains'], ['memories']);
  });

  test('干净宿主导入：重映射引用、重加密、重开读回；来源链接只按本批次写入映射重建', () async {
    final bundle = await exportMemories();
    await _seedHuman(dstDb, 'owner-dst');
    await _seedOwnerAi(
      dstDb,
      owner: 'owner-dst',
      aiAccount: 'ai-dst',
      profile: 'profile-dst',
    );
    // 目标宿主上已存在同 ID 消息（例如别的批次导入过）：E1 PR2 起，记忆来源链接
    // 只能由**本批次实际写入**的消息映射重建，不能因目标库存在同 ID 消息就自动
    // 关联；包内没有会话/消息，因此这些来源都应记为「来源缺失」。
    await _seedMessage(dstDb, 'm-src-1', 'room-src', 1);

    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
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
    expect(byId['memories']!['action'], 'import');
    expect(byId['memories']!['counts'], {'count': 2, 'excludedT2': 1});

    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(report.importedMemories, 2);
    expect(report.importedPersona, 0);
    expect(report.importedConversations, 0);
    // mem-private 引用 m-src-1；mem-group 引用 m-missing 与 m-src-1：本批次没有
    // 写入任何消息，三条来源都按「来源缺失」计数，不会误挂目标端同 ID 旧消息。
    expect(report.memorySourceMissing, 3);
    expect(report.memoryWatermarkHits, 0);

    Future<void> verifyImported() async {
      final rows = await dstDb.query(
        'SELECT * FROM encrypted_memory ORDER BY id',
      );
      expect(rows, hasLength(2));
      final byId = {for (final row in rows) row['id'] as String: row};
      expect(byId.keys, containsAll(['mem-private', 'mem-group']));
      final private = byId['mem-private']!;
      expect(private['owning_operator_id'], 'owner-dst');
      expect(private['ai_profile_id'], 'profile-dst');
      expect(private['source_account_id'], 'owner-dst');
      expect(private['about_account_id'], 'owner-dst');
      expect(private['scope_key'], 'private:profile-dst:owner-dst');
      expect(private['tier'], 't0');
      expect(private['status'], 'active');
      expect(private['evidence'], 'userStated');
      expect(private['created_at'], '2026-01-02T00:00:00.000Z');
      final body = private['encrypted_body']! as String;
      final sealed = (await srcDb.query(
        'SELECT encrypted_body FROM encrypted_memory WHERE id = ?',
        ['mem-private'],
      )).single['encrypted_body'];
      expect(body, isNot(sealed), reason: '目标宿主必须用自己的密钥重新加密');
      final opened = dstCipher.decrypt(
        body,
        aad: jsonEncode([
          'owner-dst',
          'profile-dst',
          'private:profile-dst:owner-dst',
          'mem-private',
        ]),
      );
      expect(opened.value, '喜欢喝咖啡（私有记忆）');

      final group = byId['mem-group']!;
      expect(group['scope_key'], 'group:profile-dst:room-src');
      expect(group['tier'], 't1');
      expect(group['status'], 'pending');
      expect(group['evidence'], 'inferred');
      expect(group['source_account_id'], 'owner-dst');
      expect(group['about_account_id'], 'owner-dst');
      final openedGroup = dstCipher.decrypt(
        group['encrypted_body']! as String,
        aad: jsonEncode([
          'owner-dst',
          'profile-dst',
          'group:profile-dst:room-src',
          'mem-group',
        ]),
      );
      expect(openedGroup.value, '群里提过下周搬家');

      final links = await dstDb.query(
        'SELECT memory_id, source_message_id FROM memory_source_messages ORDER BY memory_id, source_message_id',
      );
      expect(links, isEmpty, reason: '本批次没有写入消息：不得按目标库存在同 ID 消息建立来源链接');
      // T2 与别人的记忆都不应出现。
      expect(rows.any((row) => row['tier'] == 't2'), isFalse);
      expect(byId.containsKey('mem-t2'), isFalse);
      expect(byId.containsKey('mem-other'), isFalse);
    }

    await verifyImported();
    // 关闭重开：数据仍在、仍可解密。
    await dstDb.close();
    dstDb = await _open(dstPath);
    await verifyImported();
  });

  test('目标无唯一 AI profile：预检 blocker 明确，导入 fail-closed 且零写入', () async {
    final bundle = await exportMemories();
    await _seedHuman(dstDb, 'owner-dst');
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final preflight = (await ImportService().preflight(
      bundle: bundle,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isFalse);
    final blockers = (preflight['blockers']! as List)
        .cast<Map<String, Object?>>();
    expect(
      blockers.map((blocker) => '${blocker['domain']}:${blocker['code']}'),
      ['memories:requiresSingleAiProfile'],
    );
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['memories']!['action'], 'blocked');

    final result = await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await dstDb.query('SELECT * FROM encrypted_memory'), isEmpty);
  });

  test('多来源 AI profile 的记忆：预检 blocker + 导入拒绝', () async {
    final bundle = await exportMemories();
    await _seedHuman(dstDb, 'owner-dst');
    await _seedOwnerAi(
      dstDb,
      owner: 'owner-dst',
      aiAccount: 'ai-dst',
      profile: 'profile-dst',
    );
    final memories = _object(jsonDecode(bundle.file('memories.json')!));
    final entries = List<Object?>.of(memories['memories']! as List);
    entries.add(<String, Object?>{
      'memoryId': 'mem-second-ai',
      'tier': 'T0',
      'status': 'active',
      'evidence': 'userStated',
      'text': '另一个 AI 的记忆',
      'owningOperatorId': 'owner-src',
      'aiProfileId': 'profile-other-ai',
      'aiAccountId': 'ai-other-ai',
      'sourceAccountId': 'owner-src',
      'aboutAccountId': 'owner-src',
      'scope': 'private:profile-other-ai:owner-src',
      'sourceMessageIds': <String>[],
      'createdAt': '2026-01-02T00:00:00.000Z',
    });
    final files = {
      ...bundle.files,
      'memories.json': jsonEncode({'memories': entries, 'excludedT2Count': 1}),
    };
    final multi = _resign(bundle, files);
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final preflight = (await ImportService().preflight(
      bundle: multi,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isFalse);
    expect(
      (preflight['blockers']! as List).cast<Map<String, Object?>>().map(
        (blocker) => '${blocker['domain']}:${blocker['code']}',
      ),
      contains('memories:multipleSourceAiProfiles'),
    );
    final result = await ImportService().import(
      bundle: multi,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(await dstDb.query('SELECT * FROM encrypted_memory'), isEmpty);
  });

  test('目标已有同 id 记忆（属他人）：生成新 id 重加密，原行不动', () async {
    final bundle = await exportMemories();
    await _seedHuman(dstDb, 'owner-dst');
    await _seedOwnerAi(
      dstDb,
      owner: 'owner-dst',
      aiAccount: 'ai-dst',
      profile: 'profile-dst',
    );
    await _seedHuman(dstDb, 'someone-else');
    await _seedOwnerAi(
      dstDb,
      owner: 'someone-else',
      aiAccount: 'ai-someone',
      profile: 'profile-someone',
    );
    await _seedMemory(
      dstDb,
      dstCipher,
      owner: 'someone-else',
      profile: 'profile-someone',
      id: 'mem-private',
      tier: 't0',
      scope: 'private:profile-someone:someone-else',
      text: '别人的同 id 记忆',
      about: 'someone-else',
      sourceAccount: 'someone-else',
    );
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(report.importedMemories, 2);
    final rows = await dstDb.query(
      'SELECT id, owning_operator_id FROM encrypted_memory ORDER BY owning_operator_id, id',
    );
    expect(rows, hasLength(3));
    final others = rows
        .where((row) => row['owning_operator_id'] == 'someone-else')
        .toList();
    expect(others.single['id'], 'mem-private');
    final imported = rows
        .where((row) => row['owning_operator_id'] == 'owner-dst')
        .toList();
    expect(imported, hasLength(2));
    expect(imported.map((row) => row['id']), isNot(contains('mem-private')));
  });

  test('同 owner 重复导入：已存在条目跳过，不覆盖、不重复计数', () async {
    final bundle = await exportMemories();
    await _seedHuman(dstDb, 'owner-dst');
    await _seedOwnerAi(
      dstDb,
      owner: 'owner-dst',
      aiAccount: 'ai-dst',
      profile: 'profile-dst',
    );
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final first = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(first.importedMemories, 2);
    final before = await dstDb.query(
      'SELECT id, encrypted_body FROM encrypted_memory ORDER BY id',
    );
    final again = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(again.importedMemories, 0);
    final after = await dstDb.query(
      'SELECT id, encrypted_body FROM encrypted_memory ORDER BY id',
    );
    expect(after, before, reason: '已存在的记忆不覆盖、不重复插入');
  });
}
