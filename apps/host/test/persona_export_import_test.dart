/// P2-10 C3：人格（AI 配置/人格卡）域导出/导入（真实 SQLite + 生产列加密）。
///
/// 覆盖：owner 当前人格卡导出（只含本人卡、剥离密钥字段）；干净宿主导入到
/// 唯一自定义 AI profile（重加密 + initialize 历史）；重开后经真实
/// SqlitePersonaService 读回；已有人格冲突不覆盖；目标无 AI profile 时预检
/// blocker + fail-closed；旧平面 AI 配置 map 在 SQLite 落点仍显式拒绝。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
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

SqlitePersonaService _personaService(
  Database db,
  ColumnCipher cipher,
  String owner,
) => SqlitePersonaService.forOwner(
  ownerId: owner,
  actorAccountId: owner,
  database: db,
  cipher: cipher,
  clock: FakeClock(DateTime.utc(2026, 12, 5)),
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

  final srcLayers = PersonaLayers(
    p0: const {'name': '小鲸', '呼称': '主人'},
    p1: const {'style': '温柔'},
    p2: const {'boundary': '不编造事实'},
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-persona-export-');
    srcPath = '${dir.path}/src.sqlite';
    dstPath = '${dir.path}/dst.sqlite';
    srcDb = await _open(srcPath);
    dstDb = await _open(dstPath);
    await _seedHuman(srcDb, 'owner-src');
    await _seedOwnerAi(
      srcDb,
      owner: 'owner-src',
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    final initialized = await _personaService(
      srcDb,
      srcCipher,
      'owner-src',
    ).initialize(AiId.parse('profile-src'), initial: srcLayers);
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
    // 另一个 owner 的卡不得出现在 owner-src 的导出里。
    await _seedHuman(srcDb, 'owner-other');
    await _seedOwnerAi(
      srcDb,
      owner: 'owner-other',
      aiAccount: 'ai-other',
      profile: 'profile-other',
    );
    final other = await _personaService(srcDb, srcCipher, 'owner-other')
        .initialize(
          AiId.parse('profile-other'),
          initial: PersonaLayers(
            p0: const {'name': '别的人格'},
            p1: const {'style': '冷淡'},
            p2: const {'boundary': '其他边界'},
          ),
        );
    expect(other.isOk, isTrue);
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

  Future<ExportBundle> exportPersona() async => (await ExportService(
    source: OwnerDataExportSource(
      chat: InMemoryExportSource(),
      database: srcDb,
      cipher: srcCipher,
    ),
    clock: clock,
  ).export('owner-src')).value;

  Future<void> seedTarget({required bool withAi}) async {
    await _seedHuman(dstDb, 'owner-dst');
    if (withAi) {
      await _seedOwnerAi(
        dstDb,
        owner: 'owner-dst',
        aiAccount: 'ai-dst',
        profile: 'profile-dst',
      );
    }
  }

  test('导出：只含 owner 当前人格卡（版本/锁定/分层），不含他人卡', () async {
    final bundle = await exportPersona();
    final persona = _object(jsonDecode(bundle.file('persona.json')!));
    final personas = (persona['personas']! as List)
        .cast<Map<String, Object?>>();
    expect(personas, hasLength(1));
    final card = personas.single;
    expect(card['aiProfileId'], 'profile-src');
    expect(card['aiAccountId'], 'ai-src');
    expect(card['version'], 1);
    expect(card['locked'], isFalse);
    expect(card['layers'], {
      'p0': {'name': '小鲸', '呼称': '主人'},
      'p1': {'style': '温柔'},
      'p2': {'boundary': '不编造事实'},
    });
    expect(bundle.allText(), isNot(contains('别的人格')));

    final manifest = bundle.manifest();
    expect((manifest['counts']! as Map)['persona'], 1);
    final domains = {
      for (final domain
          in (manifest['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(domains['persona']!['state'], 'included');
    expect(domains['persona']!['count'], 1);
    expect(domains['persona']!['importSupported'], isTrue);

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
    expect(byId['persona']!['state'], 'included');
    expect(byId['persona']!['counts'], {'count': 1});
  });

  test('导出：锁定状态随卡导出；空账号输出 personas 空列表', () async {
    final locked = await _personaService(
      srcDb,
      srcCipher,
      'owner-src',
    ).lock(AiId.parse('profile-src'), locked: true, expectedVersion: 1);
    expect(locked.isOk, isTrue);
    final bundle = await exportPersona();
    final persona = _object(jsonDecode(bundle.file('persona.json')!));
    expect(
      (persona['personas']! as List).cast<Map<String, Object?>>().single['locked'],
      isTrue,
    );
    // 没有 AI / 没有人格卡的 owner：persona 域为空。
    await _seedHuman(srcDb, 'owner-empty');
    final empty = await ExportService(
      source: OwnerDataExportSource(
        chat: InMemoryExportSource(),
        database: srcDb,
        cipher: srcCipher,
      ),
      clock: clock,
    ).export('owner-empty');
    final emptyPersona = _object(
      jsonDecode(empty.value.file('persona.json')!),
    );
    expect(emptyPersona['personas'], isEmpty);
    expect(
      (empty.value.manifest()['counts']! as Map)['persona'],
      0,
    );
  });

  test('干净宿主导入：绑定唯一目标 AI profile，重加密 + initialize 历史，重开经真实服务读回', () async {
    final bundle = await exportPersona();
    await seedTarget(withAi: true);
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
    expect(byId['persona']!['present'], isTrue);
    expect(byId['persona']!['action'], 'import');
    expect(byId['persona']!['blockers'], isNull);

    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(report.importedPersona, 1);
    expect(report.importedMemories, 0);

    Future<void> verifyCard() async {
      final rows = await dstDb.query('SELECT * FROM persona_cards');
      expect(rows, hasLength(1));
      final row = rows.single;
      expect(row['owner_id'], 'owner-dst');
      expect(row['ai_profile_id'], 'profile-dst');
      expect(row['version'], 1);
      expect(row['locked'], 0);
      final opened = dstCipher.decrypt(
        row['encrypted_card']! as String,
        aad: jsonEncode(['owner-dst', 'profile-dst', 1, 'card']),
      );
      expect(opened.value, isNotNull);
      final decoded = _object(jsonDecode(opened.value));
      expect(decoded['p0'], {'name': '小鲸', '呼称': '主人'});
      expect(decoded['p1'], {'style': '温柔'});
      expect(decoded['p2'], {'boundary': '不编造事实'});

      final history = await dstDb.query(
        'SELECT * FROM persona_history ORDER BY version',
      );
      expect(history, hasLength(1));
      final change = history.single;
      expect(change['kind'], 'initialize');
      expect(change['version'], 1);
      expect(change['actor_id'], 'owner-dst');
      expect(change['owner_id'], 'owner-dst');
      expect(change['ai_profile_id'], 'profile-dst');
      expect(change['locked_before'], isNull);
      expect(change['locked_after'], 0);
      String open(String field, Object? sealed) => dstCipher
          .decrypt(
            sealed! as String,
            aad: jsonEncode(['owner-dst', 'profile-dst', 1, field]),
          )
          .value;
      expect(_object(jsonDecode(open('after', change['encrypted_after']))), {
        'p0': {'name': '小鲸', '呼称': '主人'},
        'p1': {'style': '温柔'},
        'p2': {'boundary': '不编造事实'},
      });
      expect(open('before', change['encrypted_before']), 'null');
      expect(
        _object(jsonDecode(open('diff', change['encrypted_diff']))),
        {
          'p0': {'name': '小鲸', '呼称': '主人'},
          'p1': {'style': '温柔'},
          'p2': {'boundary': '不编造事实'},
        },
      );
      expect(
        jsonDecode(open('reason', change['encrypted_reason'])),
        'Imported from export package',
      );
      expect(
        jsonDecode(open('evidence', change['encrypted_evidence'])),
        <Object?>[],
      );

      // 真实 PersonaService 读回：当前卡与历史都可用。
      final service = _personaService(dstDb, dstCipher, 'owner-dst');
      final current = await service.current(AiId.parse('profile-dst'));
      expect(current.isOk, isTrue, reason: '${current.failureOrNull}');
      expect(current.value.locked, isFalse);
      expect(current.value.layers.p0, {'name': '小鲸', '呼称': '主人'});
      expect(current.value.layers.p1, {'style': '温柔'});
      expect(current.value.layers.p2, {'boundary': '不编造事实'});
      final historyResult = await service.history(AiId.parse('profile-dst'));
      expect(historyResult.value, hasLength(1));
      expect(historyResult.value.single.kind, PersonaChangeKind.initialize);
    }

    await verifyCard();
    // 关闭重开：卡与历史仍可被真实服务读回（密钥来自宿主密文存储）。
    await dstDb.close();
    dstDb = await _open(dstPath);
    await verifyCard();
  });

  test('已有人格冲突：不覆盖原卡，报告 persona 冲突', () async {
    final bundle = await exportPersona();
    await seedTarget(withAi: true);
    final original = await _personaService(dstDb, dstCipher, 'owner-dst')
        .initialize(
          AiId.parse('profile-dst'),
          initial: PersonaLayers(
            p0: const {'name': '目标原有'},
            p1: const {'style': '冷静'},
            p2: const {'boundary': '原有边界'},
          ),
        );
    expect(original.isOk, isTrue);
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final preflight = (await ImportService().preflight(
      bundle: bundle,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    // 目标已有人格：预检不把它算作 blocker（导入时按冲突跳过），仍可导入其它域。
    expect(preflight['importable'], isTrue);

    final report = (await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(report.importedPersona, 0);
    expect(report.conflicts.any((conflict) => conflict.kind == 'persona'), isTrue);
    final rows = await dstDb.query('SELECT * FROM persona_cards');
    expect(rows, hasLength(1));
    expect(rows.single['version'], 1);
    final current = await _personaService(
      dstDb,
      dstCipher,
      'owner-dst',
    ).current(AiId.parse('profile-dst'));
    expect(current.value.layers.p0, {'name': '目标原有'});
    expect(
      await dstDb.query('SELECT * FROM persona_history'),
      hasLength(1),
      reason: '冲突跳过时不得追加历史',
    );
  });

  test('目标无 AI profile：预检 persona blocker，导入 fail-closed 且零写入', () async {
    final bundle = await exportPersona();
    await seedTarget(withAi: false);
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final preflight = (await ImportService().preflight(
      bundle: bundle,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isFalse);
    expect(
      (preflight['blockers']! as List)
          .cast<Map<String, Object?>>()
          .map((blocker) => '${blocker['domain']}:${blocker['code']}'),
      ['persona:requiresSingleAiProfile'],
    );
    final byId = {
      for (final domain
          in (preflight['domains']! as List).cast<Map<String, Object?>>())
        domain['id'] as String: domain,
    };
    expect(byId['persona']!['action'], 'blocked');

    final result = await ImportService().import(
      bundle: bundle,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await dstDb.query('SELECT * FROM persona_cards'), isEmpty);
    expect(await dstDb.query('SELECT * FROM persona_history'), isEmpty);
  });

  test('新格式多张人格卡：预检 blocker + 导入拒绝', () async {
    final bundle = await exportPersona();
    await seedTarget(withAi: true);
    final persona = _object(jsonDecode(bundle.file('persona.json')!));
    final cards = List<Object?>.of(persona['personas']! as List);
    cards.add(<String, Object?>{
      'aiProfileId': 'profile-second',
      'aiAccountId': 'ai-second',
      'version': 1,
      'locked': false,
      'layers': {
        'p0': {'name': '第二个'},
        'p1': {'style': '活泼'},
        'p2': {'boundary': '边界'},
      },
    });
    final files = {
      ...bundle.files,
      'persona.json': jsonEncode({'personas': cards}),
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
      (preflight['blockers']! as List)
          .cast<Map<String, Object?>>()
          .map((blocker) => '${blocker['domain']}:${blocker['code']}'),
      contains('persona:multiplePersonaCards'),
    );
    final result = await ImportService().import(
      bundle: multi,
      mode: ImportMode.personaAndConversations,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(await dstDb.query('SELECT * FROM persona_cards'), isEmpty);
  });

  test('旧平面人格 map（无 personas 列表）：SQLite 落点显式拒绝，零写入', () async {
    final bundle = await exportPersona();
    await seedTarget(withAi: true);
    final files = {
      ...bundle.files,
      'persona.json': jsonEncode({'name': '旧平面人格', 'style': '旧格式'}),
    };
    final legacy = _resign(bundle, files);
    final sink = SqliteImportSink(database: dstDb, cipher: dstCipher);
    final preflight = (await ImportService().preflight(
      bundle: legacy,
      ownerAccountId: 'owner-dst',
      sink: sink,
    )).value;
    expect(preflight['importable'], isFalse);
    expect(
      (preflight['blockers']! as List)
          .cast<Map<String, Object?>>()
          .map((blocker) => '${blocker['domain']}:${blocker['code']}'),
      contains('persona:legacyPersonaNotImportable'),
    );
    final result = await ImportService().import(
      bundle: legacy,
      mode: ImportMode.personaOnly,
      ownerAccountId: 'owner-dst',
      sink: sink,
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await dstDb.query('SELECT * FROM persona_cards'), isEmpty);
  });
}
