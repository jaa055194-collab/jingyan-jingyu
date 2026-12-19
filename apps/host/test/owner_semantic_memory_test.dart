import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/semantic_memory_migration.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/brain/semantic_memory.dart';
import 'package:jingyu_host/src/brain/semantic_memory_module.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'semantic-owner';
const _other = 'semantic-other';
const _profile = 'semantic-profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ownerAiDirectSourceMigration,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  ownerAiDirectMigration,
  ...modelsMigrations,
  aiIdentityMigration,
  bindingMigration,
  ...memoryMigrations,
  semanticMemoryMigration,
];

Future<List<int>> _rank(String query, List<String> candidates) async {
  final hits = <int>[];
  final misses = <int>[];
  for (var i = 0; i < candidates.length; i++) {
    if (candidates[i].contains('桂花')) {
      hits.add(i);
    } else {
      misses.add(i);
    }
  }
  return [...hits, ...misses];
}

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async {
    await f.close();
    await f.directory.delete(recursive: true);
  });

  test('default is off with no rows and anon/non-owner are refused', () async {
    expect(await f.read(), {
      'revision': 0,
      'semanticEnabled': false,
      'defaults': true,
      'updatedAt': null,
    });
    expect(
      await f.db.query('SELECT * FROM owner_semantic_memory_settings'),
      isEmpty,
    );

    final anon = await f.service.read(
      owner: _owner,
      device: '$_owner-device',
      bearer: '',
      ai: AiId.parse(_profile),
    );
    expect(anon.failureOrNull?.code, FailureCode.unauthenticated);
    final other = await f.service.read(
      owner: _other,
      device: '$_other-device',
      bearer: f.tokens[_other]!,
      ai: AiId.parse(_profile),
    );
    expect(other.failureOrNull?.code, FailureCode.notFound);
  });

  test('settings are strict and CAS-bound', () async {
    final cas = await f.service.setEnabled(
      owner: _owner,
      device: '$_owner-device',
      bearer: f.tokens[_owner]!,
      ai: AiId.parse(_profile),
      expectedRevision: 9,
      semanticEnabled: true,
    );
    expect(cas.failureOrNull?.code, FailureCode.conflict);

    final bad = await f.service.setEnabled(
      owner: _owner,
      device: '$_owner-device',
      bearer: f.tokens[_owner]!,
      ai: AiId.parse(_profile),
      expectedRevision: -1,
      semanticEnabled: true,
    );
    expect(bad.failureOrNull?.code, FailureCode.invalidArgument);

    final enabled = await f.enable();
    expect(enabled, {
      'revision': 1,
      'semanticEnabled': true,
      'defaults': false,
      'updatedAt': '2026-01-01T09:00:00.000Z',
    });
    expect(
      (await f.db.query('SELECT * FROM owner_semantic_memory_settings')).single,
      containsPair('semantic_enabled', 1),
    );
    final disabled = await f.setEnabled(false);
    expect(disabled['semanticEnabled'], false);
    expect(disabled['revision'], 2);
  });

  test('rank is a no-op when disabled or unavailable', () async {
    await f.consent();
    final source = await f.accept('q-off', '你还记得我喜欢什么花吗');
    await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
    await f.addMemory('m-cat', '记住我的猫叫年糕', tier: 't0', status: 'active', at: 1);
    expect(await f.rank(source.messageId), isNull);

    await f.enable();
    final unavailable = await f.rank(
      source.messageId,
      service: f.unrankedService,
    );
    expect(unavailable, isNull);
  });

  test(
    'rank orders active T0/T1 only and preserves bounded injection',
    () async {
      await f.enable();
      await f.consent();
      final source = await f.accept('q-on', '你还记得我喜欢什么花吗');
      await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
      await f.addMemory(
        'm-cat',
        '记住我的猫叫年糕',
        tier: 't0',
        status: 'active',
        at: 1,
      );
      await f.addMemory(
        'm-pending',
        '记住我会打棒球',
        tier: 't1',
        status: 'pending',
        at: 2,
      );
      await f.addMemory(
        'm-private',
        '记住私密旧账',
        tier: 't2',
        status: 'active',
        at: 3,
      );

      final result = await f.rank(source.messageId);
      expect(result, isNotNull);
      expect(result!.entries, ['记住我喜欢桂花', '记住我的猫叫年糕']);
      final use = result.toJson();
      expect(use['kind'], 'untrusted_owner_memory');
      expect(use['entries'], result.entries);

      final fresh = await f.db.transaction(
        (tx) async => f.service.isFreshInTx(tx, _owner, _profile, result),
      );
      expect(fresh, isTrue);
      await f.setEnabled(false);
      final stale = await f.db.transaction(
        (tx) async => f.service.isFreshInTx(tx, _owner, _profile, result),
      );
      expect(stale, isFalse);
    },
  );

  test('rank falls back to latest-first when ranking fails', () async {
    await f.enable();
    await f.consent();
    final source = await f.accept('q-fail', '你还记得我喜欢什么花吗');
    await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
    await f.addMemory('m-cat', '记住我的猫叫年糕', tier: 't0', status: 'active', at: 1);
    expect(await f.rank(source.messageId, throwRanking: true), isNull);
  });

  test('contextual ranker receives owner/AI/query/candidates', () async {
    await f.enable();
    await f.consent();
    final source = await f.accept('q-context', '你还记得我喜欢什么花吗');
    await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
    await f.addMemory('m-cat', '记住我的猫叫年糕', tier: 't0', status: 'active', at: 1);

    final calls =
        <({String owner, AiId ai, String query, List<String> candidates})>[];
    final contextual = OwnerSemanticMemory(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      contextualRanker: (owner, ai, query, candidates) async {
        calls.add((
          owner: owner,
          ai: ai,
          query: query,
          candidates: List<String>.of(candidates),
        ));
        // 反转候选，证明结果确实来自上下文排序器。
        return [for (var i = candidates.length - 1; i >= 0; i--) i];
      },
    );
    final result = await contextual.rank(
      owner: _owner,
      ai: AiId.parse(_profile),
      sourceMessageId: source.messageId,
    );
    expect(result, isNotNull);
    // 候选按最新优先进入（m-cat 较新）；上下文排序器反转后桂花在前。
    expect(result!.entries, ['记住我喜欢桂花', '记住我的猫叫年糕']);
    final call = calls.single;
    expect(call.owner, _owner);
    expect(call.ai, AiId.parse(_profile));
    expect(call.query, '你还记得我喜欢什么花吗');
    expect(call.candidates, ['记住我的猫叫年糕', '记住我喜欢桂花']);
  });

  test(
    'task-aware ranker receives the trusted od task and embedding attempt ids',
    () async {
      await f.enable();
      await f.consent();
      final source = await f.accept('q-context-task', '你还记得我喜欢什么花吗');
      await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
      await f.addMemory(
        'm-cat',
        '记住我的猫叫年糕',
        tier: 't0',
        status: 'active',
        at: 1,
      );

      final calls =
          <({String? taskId, String? requestId, List<String> candidates})>[];
      final contextual = OwnerSemanticMemory(
        database: f.db,
        cipher: f.cipher,
        clock: f.clock,
        contextualRanker: (owner, ai, query, candidates) async =>
            throw StateError('legacy contextual ranker must not run'),
        contextualTaskRanker:
            (owner, ai, query, candidates, {String? taskId, String? requestId}) async {
              calls.add((
                taskId: taskId,
                requestId: requestId,
                candidates: List<String>.of(candidates),
              ));
              return [for (var i = 0; i < candidates.length; i++) i];
            },
      );
      final result = await contextual.rank(
        owner: _owner,
        ai: AiId.parse(_profile),
        sourceMessageId: source.messageId,
      );
      expect(result, isNotNull);
      final expectedTask =
          'od_${sha256.convert(utf8.encode(jsonEncode([source.messageId, _profile]))).toString().substring(0, 56)}';
      final call = calls.single;
      expect(call.taskId, expectedTask);
      expect(call.requestId, '${expectedTask}_embedding');
      expect(call.candidates, ['记住我的猫叫年糕', '记住我喜欢桂花']);
      expect(result!.entries, ['记住我的猫叫年糕', '记住我喜欢桂花']);
    },
  );

  test(
    'contextual ranker precedes the legacy ranker; absent keeps legacy',
    () async {
      await f.enable();
      await f.consent();
      final source = await f.accept('q-precedence', '你还记得我喜欢什么花吗');
      await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
      await f.addMemory(
        'm-cat',
        '记住我的猫叫年糕',
        tier: 't0',
        status: 'active',
        at: 1,
      );

      // 既有 ranker（_rank）把“桂花”放第一；contextual 故意保持最新优先，必须生效。
      final contextual = OwnerSemanticMemory(
        database: f.db,
        cipher: f.cipher,
        clock: f.clock,
        ranker: _rank,
        contextualRanker: (owner, ai, query, candidates) async => [
          for (var i = 0; i < candidates.length; i++) i,
        ],
      );
      final result = await contextual.rank(
        owner: _owner,
        ai: AiId.parse(_profile),
        sourceMessageId: source.messageId,
      );
      expect(result!.entries, ['记住我的猫叫年糕', '记住我喜欢桂花']);

      // 不提供 contextualRanker 时，旧 ranker 行为完全不变（桂花优先）。
      final legacy = await f.rank(source.messageId);
      expect(legacy!.entries, ['记住我喜欢桂花', '记住我的猫叫年糕']);
    },
  );

  test('contextual ranker failure keeps the latest-first fallback', () async {
    await f.enable();
    await f.consent();
    final source = await f.accept('q-context-fail', '你还记得我喜欢什么花吗');
    await f.addMemory('m-flower', '记住我喜欢桂花', tier: 't0', status: 'active');
    await f.addMemory('m-cat', '记住我的猫叫年糕', tier: 't0', status: 'active', at: 1);
    final failing = OwnerSemanticMemory(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      contextualRanker: (owner, ai, query, candidates) async {
        throw StateError('embedding unavailable');
      },
    );
    final result = await failing.rank(
      owner: _owner,
      ai: AiId.parse(_profile),
      sourceMessageId: source.messageId,
    );
    expect(result, isNull);
  });

  test(
    'module maps anonymous, non-owner, strict and conflict statuses',
    () async {
      await f.consent();
      final router = Router();
      OwnerSemanticMemoryModule(f.service, f.auth).mount(router);
      final pipeline = Pipeline(router: router, authenticate: f.auth);
      Future<HostResponse> call(
        String method,
        String path, {
        Object? body,
        String? actor = _owner,
      }) => pipeline.handle(
        HostRequest(
          method: method,
          path: path,
          body: body,
          headers: {
            if (actor != null) 'authorization': 'Bearer ${f.tokens[actor]}',
          },
        ),
      );
      final path = '/api/v1/ai-profiles/$_profile/owner-auto-memory/semantic';

      expect((await call('GET', path, actor: null)).status, 401);
      expect((await call('GET', path, actor: _other)).status, 404);
      expect((await call('GET', path, body: {'a': 1})).status, 400);
      expect(
        (await call('PUT', path, body: {'expectedRevision': 0})).status,
        400,
      );
      expect(
        (await call(
          'PUT',
          path,
          body: {'expectedRevision': 0, 'semanticEnabled': 'yes'},
        )).status,
        400,
      );
      expect(
        (await call(
          'PUT',
          path,
          body: {'expectedRevision': 9, 'semanticEnabled': true},
        )).status,
        409,
      );
      final enabled = await call(
        'PUT',
        path,
        body: {'expectedRevision': 0, 'semanticEnabled': true},
      );
      expect(enabled.status, 200);
      expect((enabled.json as Map)['semanticEnabled'], true);
      expect(
        (await call(
          'PUT',
          path,
          body: {'expectedRevision': 0, 'semanticEnabled': true},
        )).status,
        409,
      );
    },
  );
}

final class _Fixture {
  _Fixture(this.directory, this.clock);
  final Directory directory;
  final FakeClock clock;
  final tokens = <String, String>{};
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late OwnerSemanticMemory service;
  late OwnerSemanticMemory unrankedService;
  late OwnerAiDirectIncoming incoming;
  String? conversationId;

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp('semantic-memory-');
    final clock = FakeClock(DateTime.utc(2026, 1, 1, 9));
    final f = _Fixture(directory, clock);
    f.db = await SqliteDatabase.open(
      '${directory.path}/memory.sqlite',
      migrations: _migrations,
    );
    f.cipher = AesGcmColumnCipher(List.filled(32, 7));
    f.service = OwnerSemanticMemory(
      database: f.db,
      cipher: f.cipher,
      clock: clock,
      ranker: _rank,
    );
    f.unrankedService = OwnerSemanticMemory(
      database: f.db,
      cipher: f.cipher,
      clock: clock,
    );
    f.incoming = OwnerAiDirectIncoming(
      database: f.db,
      messages: SqliteMessageStore(
        database: f.db,
        cipher: f.cipher,
        clock: clock,
      ),
    );

    for (final human in [_owner, _other]) {
      await f.db.execute(
        "INSERT INTO account VALUES(?,?,'human',?,0,'test-only',0,0)",
        [human, human, human == _other ? 1 : 0],
      );
    }
    await f.db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      'semantic-ai',
      'Fixture',
    ]);
    await f.db.execute('INSERT INTO ai_operator VALUES(?,?)', [
      'semantic-ai',
      _owner,
    ]);
    await f.db.execute('INSERT INTO ai_profile VALUES(?,?)', [
      _profile,
      'semantic-ai',
    ]);

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      f.tokens[actor] = token;
      final now = clock.now();
      final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      await f.db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        expires,
        now.millisecondsSinceEpoch,
      ]);
      await f.db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        expires,
      ]);
    }
    return f;
  }

  Future<Principal?> auth(HostRequest request) async {
    final header = request.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    final bearer = header.substring(7).trim();
    for (final entry in tokens.entries) {
      if (entry.value == bearer) {
        return Principal(accountId: entry.key, deviceId: '${entry.key}-device');
      }
    }
    return null;
  }

  Future<void> consent() async {
    final result = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    conversationId = result.value['conversationId']! as String;
  }

  Future<Map<String, Object?>> read() async {
    final result = await service.read(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> setEnabled(bool enabled) async {
    final current = await read();
    final result = await service.setEnabled(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      expectedRevision: current['revision']! as int,
      semanticEnabled: enabled,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> enable() => setEnabled(true);

  Future<StoredMessage> accept(String clientId, String text) async {
    final result = await incoming.append(
      conversationId: conversationId!,
      senderId: _owner,
      clientMsgId: clientId,
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value.message;
  }

  Future<void> addMemory(
    String id,
    String text, {
    required String tier,
    required String status,
    int at = 0,
  }) async {
    final createdAt = DateTime.utc(2026, 1, 1, 9, at);
    final aad = jsonEncode([_owner, _profile, 'private:$_profile:$_owner', id]);
    await db.execute(
      '''INSERT INTO encrypted_memory
(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,
scope_key,tier,status,evidence,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
      [
        id,
        _owner,
        _profile,
        _owner,
        _owner,
        'private:$_profile:$_owner',
        tier,
        status,
        'userStated',
        cipher.encrypt(text, aad: aad),
        createdAt.toUtc().toIso8601String(),
      ],
    );
  }

  Future<SemanticMemoryUse?> rank(
    String sourceMessageId, {
    OwnerSemanticMemory? service,
    bool throwRanking = false,
  }) async {
    if (throwRanking) {
      final failing = OwnerSemanticMemory(
        database: db,
        cipher: cipher,
        clock: clock,
        ranker: _throwRanking,
      );
      return failing.rank(
        owner: _owner,
        ai: AiId.parse(_profile),
        sourceMessageId: sourceMessageId,
      );
    }
    return (service ?? this.service).rank(
      owner: _owner,
      ai: AiId.parse(_profile),
      sourceMessageId: sourceMessageId,
    );
  }

  Future<void> close() async {
    await db.close();
    cipher.dispose();
  }
}

Future<List<int>> _throwRanking(String query, List<String> candidates) async {
  throw StateError('Kurolace runtime unavailable');
}
