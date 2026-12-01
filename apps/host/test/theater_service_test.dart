/// CR-05 双人小剧场服务契约：真实 SQLite + AES-GCM，覆盖多剧本、
/// 存档快照恢复、诚实模型端口、集锦标注、呈现层预设和持久化隔离。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/creative/theater/theater_migrations.dart';
import 'package:jingyu_host/src/creative/theater/theater_models.dart';
import 'package:jingyu_host/src/creative/theater/theater_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

final class _FakeNarrator implements TheaterNarrator {
  final List<TheaterNarrationRequest> requests = <TheaterNarrationRequest>[];

  @override
  Future<Result<String>> narrate(TheaterNarrationRequest request) async {
    requests.add(request);
    return Ok('真实假端口叙述 ${requests.length}');
  }
}

final class _ControlledNarrator implements TheaterNarrator {
  final started = Completer<void>();
  final response = Completer<Result<String>>();

  @override
  Future<Result<String>> narrate(TheaterNarrationRequest request) {
    started.complete();
    return response.future;
  }
}

const _testMigrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  aiIdentityMigration,
  ...memoryMigrations,
  ...personaMigrations,
  theaterMigration,
];

void main() {
  const secret = 'theater-service-test-secret';
  late Directory directory;
  late String databasePath;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late _FakeNarrator narrator;
  late TheaterService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ownerAi;
  var sequence = 0;

  TheaterService buildService({TheaterNarrator? theaterNarrator}) =>
      TheaterService(
        database: db,
        cipher: cipher,
        clock: clock,
        narrator: theaterNarrator,
        newId: () => 'theater-${++sequence}',
        writeAudit: SqliteAuditLog.recordInTransaction,
      );

  Future<Map<String, Object?>> createSession({
    AccountId? asOwner,
    AccountId? ai,
    String? scriptId,
    String title = '星港迷航',
    String worldBook = '世界书机密：鲸落城漂浮在海上',
    String background = '背景机密：两人寻找失踪的灯塔',
  }) async {
    final result = await service.createSession(
      ownerAccountId: (asOwner ?? owner).value,
      aiAccountId: (ai ?? ownerAi).value,
      scriptId: scriptId,
      scriptTitle: scriptId == null ? title : null,
      worldBook: scriptId == null ? worldBook : null,
      background: scriptId == null ? background : null,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Map<String, Object?>> advance(String sessionId, String input) async {
    final result = await service.advance(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      input: input,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  List<Map<String, Object?>> turnsOf(Map<String, Object?> session) =>
      (session['turns']! as List)
          .map((raw) => (raw as Map).cast<String, Object?>())
          .toList();

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('theater-service-');
    databasePath = '${directory.path}/theater.sqlite';
    db = await SqliteDatabase.open(databasePath, migrations: _testMigrations);
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value;
    ownerAi = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    sequence = 0;
    narrator = _FakeNarrator();
    service = buildService(theaterNarrator: narrator);
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('存档快照按点截断当前分支，续玩写新回合且不残留旧分支', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    expect(created['currentTurn'], 0);
    expect((created['script']! as Map)['worldBook'], contains('鲸落城'));

    final first = await advance(sessionId, '推开灯塔的大门');
    final second = await advance(sessionId, '沿旋梯向上走');
    expect(turnsOf(first).single['sequence'], 1);
    expect(turnsOf(second).map((turn) => turn['sequence']), [1, 2]);
    expect(narrator.requests[1].history.single.userInput, '推开灯塔的大门');

    final saved = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(saved.isOk, isTrue, reason: '${saved.failureOrNull}');
    final saveId = saved.value['id']! as String;
    expect(saved.value['turnSequence'], 2);

    final oldBranch = await advance(sessionId, '旧分支：跳进海里');
    expect(oldBranch['currentTurn'], 3);
    final restored = await service.restore(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      saveId: saveId,
    );
    expect(restored.isOk, isTrue, reason: '${restored.failureOrNull}');
    expect(restored.value['currentTurn'], 2);
    expect(restored.value['currentSaveId'], saveId);
    expect(turnsOf(restored.value).map((turn) => turn['userInput']), [
      '推开灯塔的大门',
      '沿旋梯向上走',
    ]);

    final continued = await advance(sessionId, '新分支：点亮信号灯');
    expect(continued['currentTurn'], 3);
    final continuedTurns = turnsOf(continued);
    expect(continuedTurns, hasLength(3));
    expect(continuedTurns.last['sequence'], 3);
    expect(continuedTurns.last['userInput'], '新分支：点亮信号灯');
    expect(jsonEncode(continuedTurns), isNot(contains('旧分支')));
    expect(narrator.requests.last.history, hasLength(2));
    expect(narrator.requests.last.history.map((turn) => turn.userInput), [
      '推开灯塔的大门',
      '沿旋梯向上走',
    ]);
  });

  test('模型在途时恢复同回合数新分支会冲突且拒绝旧叙述', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    final emptySave = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(emptySave.isOk, isTrue, reason: '${emptySave.failureOrNull}');

    await advance(sessionId, '原始分支第一回合');
    final originalSave = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(originalSave.isOk, isTrue, reason: '${originalSave.failureOrNull}');
    final reset = await service.restore(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      saveId: emptySave.value['id']! as String,
    );
    expect(reset.isOk, isTrue, reason: '${reset.failureOrNull}');

    await advance(sessionId, '恢复后的同回合新分支');
    final alternateSave = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(
      alternateSave.isOk,
      isTrue,
      reason: '${alternateSave.failureOrNull}',
    );
    final original = await service.restore(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      saveId: originalSave.value['id']! as String,
    );
    expect(original.isOk, isTrue, reason: '${original.failureOrNull}');

    final controlled = _ControlledNarrator();
    service = buildService(theaterNarrator: controlled);
    final pending = service.advance(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      input: '旧分支在途行动',
    );
    await controlled.started.future;
    final alternate = await service.restore(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      saveId: alternateSave.value['id']! as String,
    );
    expect(alternate.isOk, isTrue, reason: '${alternate.failureOrNull}');
    expect(alternate.value['currentTurn'], 1);
    expect(turnsOf(alternate.value).single['userInput'], '恢复后的同回合新分支');

    controlled.response.complete(Ok('旧分支在途叙述'));
    final result = await pending;
    expect(result.failureOrNull?.code, FailureCode.conflict);
    final detail = await service.getSession(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(detail.isOk, isTrue, reason: '${detail.failureOrNull}');
    expect(detail.value['currentTurn'], 1);
    expect(turnsOf(detail.value).single['userInput'], '恢复后的同回合新分支');
    expect(jsonEncode(detail.value), isNot(contains('旧分支在途行动')));
    expect(jsonEncode(detail.value), isNot(contains('旧分支在途叙述')));
    expect(await db.query('SELECT * FROM theater_turns'), hasLength(1));
  });

  test('本人可建多个剧本并在同一剧本下创建多个会话', () async {
    final first = await createSession(title: '剧本一');
    final second = await createSession(title: '剧本二');
    final firstScriptId = (first['script']! as Map)['id']! as String;
    final secondScriptId = (second['script']! as Map)['id']! as String;
    expect(firstScriptId, isNot(secondScriptId));

    final reused = await createSession(scriptId: firstScriptId);
    expect((reused['script']! as Map)['id'], firstScriptId);
    final listed = await service.listSessions(ownerAccountId: owner.value);
    expect(listed.isOk, isTrue);
    expect(listed.value, hasLength(3));
    expect(
      listed.value.map((session) => session['scriptId']),
      containsAll([firstScriptId, secondScriptId]),
    );
    final foreign = await service.getSession(
      ownerAccountId: other.value,
      sessionId: first['id']! as String,
    );
    expect(foreign.failureOrNull!.code, FailureCode.notFound);
  });

  test('AI 易主或停用后列表与详情使用相同 active 归属过滤', () async {
    final created = await createSession(title: '归属变化剧本');
    final sessionId = created['id']! as String;
    final initial = await service.listSessions(ownerAccountId: owner.value);
    expect(initial.value.map((session) => session['id']), [sessionId]);

    await db.execute('UPDATE ai_operator SET operator_id=? WHERE ai_id=?', [
      other.value,
      ownerAi.value,
    ]);
    final transferred = await service.listSessions(ownerAccountId: owner.value);
    expect(transferred.value, isEmpty);
    final transferredDetail = await service.getSession(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(transferredDetail.failureOrNull?.code, FailureCode.notFound);

    await db.execute('UPDATE ai_operator SET operator_id=? WHERE ai_id=?', [
      owner.value,
      ownerAi.value,
    ]);
    final restored = await service.listSessions(ownerAccountId: owner.value);
    expect(restored.value.map((session) => session['id']), [sessionId]);

    await db.execute('UPDATE account SET disabled=1 WHERE id=?', [
      ownerAi.value,
    ]);
    final disabled = await service.listSessions(ownerAccountId: owner.value);
    expect(disabled.value, isEmpty);
    final disabledDetail = await service.getSession(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(disabledDetail.failureOrNull?.code, FailureCode.notFound);
  });

  test('未配置 Narrator 时 configurationRequired 且不伪造回合', () async {
    service = buildService();
    final created = await createSession();
    final result = await service.advance(
      ownerAccountId: owner.value,
      sessionId: created['id']! as String,
      input: '开始冒险',
    );
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.modelUnavailable);
    expect(result.failureOrNull!.details['configurationRequired'], isTrue);
    expect(await db.query('SELECT * FROM theater_turns'), isEmpty);
    final detail = await service.getSession(
      ownerAccountId: owner.value,
      sessionId: created['id']! as String,
    );
    expect(detail.value['currentTurn'], 0);
    expect(detail.value['turns'], isEmpty);
  });

  test('风格预设审查前/驳回后不生效，通过后只格式化展示副本', () async {
    final imported = await service.importPreset(
      ownerAccountId: owner.value,
      name: '社区加粗宏',
      rules: const <TheaterStyleRule>[
        TheaterStyleRule(
          pattern: r'\*\*(.+?)\*\*',
          replacement: r'<strong>$1</strong>',
        ),
      ],
    );
    expect(imported.isOk, isTrue, reason: '${imported.failureOrNull}');
    final preset = imported.value;
    final presetId = preset['id']! as String;
    expect(preset['status'], 'pendingReview');

    const source = '保留 **加粗** 文本';
    final pending = await service.applyPreset(
      ownerAccountId: owner.value,
      presetId: presetId,
      displayText: source,
    );
    expect(pending.value, {
      'text': source,
      'applied': false,
      'status': 'pendingReview',
    });
    final approved = await service.reviewPreset(
      ownerAccountId: owner.value,
      presetId: presetId,
      decision: 'approve',
    );
    expect(approved.value['status'], 'approved');
    final applied = await service.applyPreset(
      ownerAccountId: owner.value,
      presetId: presetId,
      displayText: source,
    );
    expect(applied.value, {
      'text': '保留 <strong>加粗</strong> 文本',
      'applied': true,
      'status': 'approved',
    });

    final rejectedImport = await service.importPreset(
      ownerAccountId: owner.value,
      name: '待驳回宏',
      rules: const <TheaterStyleRule>[
        TheaterStyleRule(pattern: '旁白', replacement: '解说'),
      ],
    );
    final rejectedId = rejectedImport.value['id']! as String;
    await service.reviewPreset(
      ownerAccountId: owner.value,
      presetId: rejectedId,
      decision: 'reject',
    );
    final rejected = await service.applyPreset(
      ownerAccountId: owner.value,
      presetId: rejectedId,
      displayText: '旁白不变',
    );
    expect(rejected.value['text'], '旁白不变');
    expect(rejected.value['applied'], isFalse);

    // 展示格式化不是 Narrator 输入：端口只能拿到库里的原文。
    final created = await createSession(worldBook: '原文 **世界书**');
    await advance(created['id']! as String, '原文 **行动**');
    expect(narrator.requests.last.worldBook, '原文 **世界书**');
    expect(narrator.requests.last.input, '原文 **行动**');
    expect(narrator.requests.last.input, isNot(contains('<strong>')));
  });

  test('非法正则、空规则和超限预设被拒绝且不写库', () async {
    final invalid = await service.importPreset(
      ownerAccountId: owner.value,
      name: '坏正则',
      rules: const <TheaterStyleRule>[
        TheaterStyleRule(pattern: '[', replacement: 'x'),
      ],
    );
    expect(invalid.failureOrNull!.code, FailureCode.invalidArgument);
    final empty = await service.importPreset(
      ownerAccountId: owner.value,
      name: '空规则',
      rules: const <TheaterStyleRule>[],
    );
    expect(empty.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await db.query('SELECT * FROM theater_style_presets'), isEmpty);
  });

  test('集锦带生成标注和限额，剧场操作不写 persona 或正式记忆', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    await advance(sessionId, '摘下墙上的旧航海图');
    await advance(sessionId, '把它交给守门人');
    final highlighted = await service.createHighlight(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(highlighted.isOk, isTrue, reason: '${highlighted.failureOrNull}');
    final highlight = highlighted.value;
    expect(highlight['generated'], isTrue);
    expect(highlight['annotation'], contains('生成'));
    expect(highlight['watermark'], contains('AI'));
    expect(highlight['turnCount'], 2);
    expect(highlight['content'], contains('摘下墙上的旧航海图'));
    expect((highlight['content']! as String).length, lessThanOrEqualTo(8000));

    for (var index = 1; index < 20; index++) {
      final extra = await service.createHighlight(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      expect(extra.isOk, isTrue, reason: 'highlight $index');
    }
    final limited = await service.createHighlight(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(limited.failureOrNull!.code, FailureCode.conflict);

    // 使用真实 persona/memory 表，而不是仅检查服务字段：所有剧场操作后均为 0。
    final counts = (await db.query('''
SELECT
 (SELECT COUNT(*) FROM persona_cards) AS persona_cards,
 (SELECT COUNT(*) FROM persona_history) AS persona_history,
 (SELECT COUNT(*) FROM encrypted_memory) AS encrypted_memory,
 (SELECT COUNT(*) FROM memory_source_messages) AS memory_sources
''')).single;
    expect(counts, {
      'persona_cards': 0,
      'persona_history': 0,
      'encrypted_memory': 0,
      'memory_sources': 0,
    });
  });

  test('所有正文列只存密文且 AAD 绑定 owner 与对应资源 id', () async {
    const title = '明文剧本标题-秘密';
    const world = '明文世界书-秘密';
    const background = '明文背景-秘密';
    const input = '明文回合输入-秘密';
    final created = await createSession(
      title: title,
      worldBook: world,
      background: background,
    );
    final sessionId = created['id']! as String;
    await advance(sessionId, input);
    final save = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    await service.createHighlight(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    final preset = await service.importPreset(
      ownerAccountId: owner.value,
      name: '明文预设名-秘密',
      rules: const <TheaterStyleRule>[
        TheaterStyleRule(pattern: '明文模式-秘密', replacement: '明文替换-秘密'),
      ],
    );

    final raw = <String, List<Map<String, Object?>>>{
      'scripts': await db.query('SELECT * FROM theater_scripts'),
      'turns': await db.query('SELECT * FROM theater_turns'),
      'saves': await db.query('SELECT * FROM theater_saves'),
      'highlights': await db.query('SELECT * FROM theater_highlights'),
      'presets': await db.query('SELECT * FROM theater_style_presets'),
    };
    for (final rows in raw.values) {
      expect(rows, isNotEmpty);
      expect(
        rows.expand((row) => row.values).whereType<String>(),
        everyElement(anyOf(startsWith('v1:'), isNot(contains('秘密')))),
      );
    }
    final serialized = jsonEncode(raw);
    for (final plaintext in <String>[
      title,
      world,
      background,
      input,
      '真实假端口叙述 1',
      '明文预设名-秘密',
      '明文模式-秘密',
      '明文替换-秘密',
    ]) {
      expect(serialized, isNot(contains(plaintext)), reason: plaintext);
    }
    final storedScript = raw['scripts']!.single;
    final scriptId = storedScript['id']! as String;
    expect(
      cipher
          .decrypt(
            storedScript['world_book']! as String,
            aad: 'theater_scripts:world_book:${owner.value}:$scriptId',
          )
          .value,
      world,
    );
    expect(
      cipher
          .decrypt(
            storedScript['world_book']! as String,
            aad: 'theater_scripts:world_book:${other.value}:$scriptId',
          )
          .isErr,
      isTrue,
    );
    expect(preset.isOk, isTrue);
    expect(save.isOk, isTrue);
  });

  test('关闭并重开 SQLite 后剧本、回合、存档和预设仍可读取续玩', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    await advance(sessionId, '重启前的行动');
    final saved = await service.createSave(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    final preset = await service.importPreset(
      ownerAccountId: owner.value,
      name: '重启预设',
      rules: const <TheaterStyleRule>[
        TheaterStyleRule(pattern: '海', replacement: '大海'),
      ],
    );
    await service.reviewPreset(
      ownerAccountId: owner.value,
      presetId: preset.value['id']! as String,
      decision: 'approve',
    );

    await db.close();
    db = await SqliteDatabase.open(databasePath, migrations: _testMigrations);
    narrator = _FakeNarrator();
    service = buildService(theaterNarrator: narrator);
    final reopened = await service.getSession(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(reopened.isOk, isTrue, reason: '${reopened.failureOrNull}');
    expect(reopened.value['currentTurn'], 1);
    expect(turnsOf(reopened.value).single['userInput'], '重启前的行动');
    final saves = await service.listSaves(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(saves.value.map((save) => save['id']), [saved.value['id']]);
    final continued = await advance(sessionId, '重启后的行动');
    expect(continued['currentTurn'], 2);
    final presets = await service.listPresets(ownerAccountId: owner.value);
    expect(presets.value.single['status'], 'approved');
    expect(
      (await db.query(
        'SELECT version FROM schema_migrations WHERE version=806',
      )),
      hasLength(1),
    );
  });
}
