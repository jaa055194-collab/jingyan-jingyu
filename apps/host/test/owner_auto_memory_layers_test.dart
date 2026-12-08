import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory_module.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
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

const _owner = 'layers-owner';
const _other = 'layers-other';
const _ai = 'layers-ai';
const _profile = 'layers-profile';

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
  ownerAutoMemoryMigration,
];

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async {
    await f.close();
    await f.directory.delete(recursive: true);
  });

  Future<OwnerAutoMemoryUse?> inject(String sourceMessageId) =>
      f.db.transaction((tx) async {
        final grant = await OwnerAiDirectConsent.resolveInTx(
          tx,
          ownerAccountId: _owner,
          conversationId: f.conversationId!,
        );
        return f.autoMemory.forSourceInTx(tx, grant!, sourceMessageId);
      });

  test('owner confirm activates a pending T1 and makes it injectable', () async {
    await f.consent();
    await f.bind();
    await f.enable();
    final pending = await f.accept('p1', '我最近睡得很晚');
    await f.capture(pending);
    final list = await f.list();
    final entry = (list['entries']! as List)
        .cast<Map<String, Object?>>()
        .single;
    expect(entry['tier'], 't1');
    expect(entry['status'], 'pending');

    final confirmed = await f.confirm(
      entry['id']! as String,
      list['revision']! as int,
    );
    expect(confirmed['revision'], (list['revision']! as int) + 1);
    final after = (confirmed['entries']! as List)
        .cast<Map<String, Object?>>()
        .single;
    expect(after['status'], 'active');
    expect(after['tier'], 't1');

    // A freshly accepted source after the confirm carries the new revision and
    // must now inject the confirmed T1 text.
    f.clock.advance(const Duration(seconds: 1));
    final fresh = await f.accept('p2', '今天也早睡');
    await f.capture(fresh);
    final use = await inject(fresh.messageId);
    expect(use, isNotNull);
    expect(use!.entries, contains('我最近睡得很晚'));

    final audit = jsonEncode(await f.db.query('SELECT * FROM audit_log'));
    expect(audit, contains('owner_auto_memory.confirm'));
    expect(audit, isNot(contains('我最近睡得很晚')));
  });

  test('owner reject removes a pending T1 and it never injects', () async {
    await f.consent();
    await f.bind();
    await f.enable();
    final pending = await f.accept('p1', '我最近睡得很晚');
    await f.capture(pending);
    final list = await f.list();
    final entry = (list['entries']! as List)
        .cast<Map<String, Object?>>()
        .single;

    final rejected = await f.reject(
      entry['id']! as String,
      list['revision']! as int,
    );
    expect(rejected['revision'], (list['revision']! as int) + 1);
    expect(rejected['entries']! as List, isEmpty);
    expect(
      await f.db.query(
        "SELECT * FROM encrypted_memory WHERE status='rejected'",
      ),
      hasLength(1),
    );

    f.clock.advance(const Duration(seconds: 1));
    final fresh = await f.accept('p2', '今天也早睡');
    await f.capture(fresh);
    final use = await inject(fresh.messageId);
    expect(use?.entries ?? const <String>[], isNot(contains('我最近睡得很晚')));

    final audit = jsonEncode(await f.db.query('SELECT * FROM audit_log'));
    expect(audit, contains('owner_auto_memory.reject'));
    expect(audit, isNot(contains('我最近睡得很晚')));
  });

  test(
    'confirm and reject are CAS-bound and only apply to pending entries',
    () async {
      await f.consent();
      await f.bind();
      await f.enable();
      final active = await f.accept('a1', '记住我喜欢桂花');
      await f.capture(active);
      final pending = await f.accept('p1', '我最近睡得很晚');
      await f.capture(pending);
      final list = await f.list();
      final entries = (list['entries']! as List).cast<Map<String, Object?>>();
      final activeId =
          entries.firstWhere((e) => e['status'] == 'active')['id']! as String;
      final pendingId =
          entries.firstWhere((e) => e['status'] == 'pending')['id']! as String;
      final revision = list['revision']! as int;

      // Stale revision is a conflict, never a silent success.
      expect(
        (await f.autoMemory.confirmEntry(
          owner: _owner,
          device: '$_owner-device',
          bearer: f.tokens[_owner]!,
          ai: AiId.parse(_profile),
          memoryId: pendingId,
          expectedRevision: revision + 5,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      // An already-active entry cannot be confirmed or rejected again.
      expect(
        (await f.autoMemory.confirmEntry(
          owner: _owner,
          device: '$_owner-device',
          bearer: f.tokens[_owner]!,
          ai: AiId.parse(_profile),
          memoryId: activeId,
          expectedRevision: revision,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      expect(
        (await f.autoMemory.rejectEntry(
          owner: _owner,
          device: '$_owner-device',
          bearer: f.tokens[_owner]!,
          ai: AiId.parse(_profile),
          memoryId: activeId,
          expectedRevision: revision,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      // Unknown entry is a 404.
      expect(
        (await f.autoMemory.confirmEntry(
          owner: _owner,
          device: '$_owner-device',
          bearer: f.tokens[_owner]!,
          ai: AiId.parse(_profile),
          memoryId: 'missing-entry',
          expectedRevision: revision,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
    },
  );

  test('a model actor can never confirm memory', () async {
    await f.consent();
    await f.bind();
    await f.enable();
    final pending = await f.accept('p1', '我最近睡得很晚');
    await f.capture(pending);
    final list = await f.list();
    final id =
        (list['entries']! as List).cast<Map<String, Object?>>().single['id']!
            as String;

    final store = MemoryStore(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      authorizer: const OwnerPrivateMemoryAuthorization(),
    );
    final result = await store.transition(
      MemoryContext(
        owningOperatorId: _owner,
        aiProfileId: _profile,
        talkingWith: _owner,
        actorAccountId: _ai,
        isModelActor: true,
      ),
      id,
      MemoryStatus.active,
    );
    expect(result.failureOrNull?.code, FailureCode.forbidden);
    expect(
      (await f.db.query('SELECT status FROM encrypted_memory WHERE id=?', [
        id,
      ])).single['status'],
      'pending',
    );
  });

  test(
    'T2 is owner-managed only: never in the normal list, injection or export',
    () async {
      await f.consent();
      await f.bind();
      await f.enable();
      final active = await f.accept('a1', '记住我喜欢桂花');
      await f.capture(active);
      final list = await f.list();
      final id =
          (list['entries']! as List).cast<Map<String, Object?>>().single['id']!
              as String;

      // The owner explicitly marks the captured entry private (T2). No automatic
      // T2 capture exists; this is the only path into T2.
      final marked = await f.markPrivate(id, list['revision']! as int);
      expect(marked['revision'], (list['revision']! as int) + 1);
      final privateEntries = (marked['entries']! as List)
          .cast<Map<String, Object?>>();
      expect(privateEntries, hasLength(1));
      expect(privateEntries.single['tier'], 't2');
      expect(privateEntries.single['id'], id);

      // Normal list excludes T2 entirely.
      expect((await f.list())['entries']! as List, isEmpty);

      // Even an active T2 is never injected.
      f.clock.advance(const Duration(seconds: 1));
      final fresh = await f.accept('a2', '今天也桂花');
      await f.capture(fresh);
      final use = await inject(fresh.messageId);
      expect(use?.entries ?? const <String>[], isNot(contains('记住我喜欢桂花')));

      // Export policy forbids T2 plaintext export.
      expect(const MemoryPolicy().mayExport(tier: MemoryTier.t2), isFalse);

      // The private surface is owner-only and deletable.
      final privateList = await f.listPrivate();
      expect((privateList['entries']! as List), hasLength(1));
      final deleted = await f.deletePrivate(
        id,
        privateList['revision']! as int,
      );
      expect(deleted['entries']! as List, isEmpty);
      final audit = jsonEncode(await f.db.query('SELECT * FROM audit_log'));
      expect(audit, contains('owner_auto_memory.private'));
      expect(audit, isNot(contains('喜欢桂花')));
    },
  );

  test('a stored active T2 row is excluded from list and injection', () async {
    await f.consent();
    await f.bind();
    await f.enable();
    final source = await f.accept('s1', '记住我喜欢桂花');
    await f.capture(source);
    // Simulate a T2 row already present in the shared store (owner-private
    // scope, active). The manager and injection must still exclude it.
    await f.db.execute(
      "UPDATE encrypted_memory SET tier='t2' WHERE owning_operator_id=? AND ai_profile_id=?",
      [_owner, _profile],
    );
    expect((await f.list())['entries']! as List, isEmpty);
    final use = await inject(source.messageId);
    expect(use, isNull);
    // It is visible only on the owner-only private surface.
    expect((await f.listPrivate())['entries']! as List, hasLength(1));
  });

  test(
    'module exposes confirm/reject/private routes with strict auth and CAS',
    () async {
      await f.consent();
      await f.bind();
      await f.enable();
      final pending = await f.accept('p1', '我最近睡得很晚');
      await f.capture(pending);
      final list = await f.list();
      final id =
          (list['entries']! as List).cast<Map<String, Object?>>().single['id']!
              as String;
      final revision = list['revision']! as int;

      final router = Router();
      OwnerAutoMemoryModule(f.autoMemory, f.auth).mount(router);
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
      String entryRoute(String constant) => constant
          .replaceFirst('{aiId}', _profile)
          .replaceFirst('{memoryId}', id);

      final confirmPath = entryRoute(Routes.aiOwnerAutoMemoryConfirm);
      final rejectPath = entryRoute(Routes.aiOwnerAutoMemoryReject);
      final markPath = entryRoute(Routes.aiOwnerAutoMemoryMarkPrivate);
      final privatePath = Routes.aiOwnerAutoMemoryPrivate.replaceFirst(
        '{aiId}',
        _profile,
      );
      final listPath = Routes.aiOwnerAutoMemory.replaceFirst(
        '{aiId}',
        _profile,
      );
      final privateEntryPath = Routes.aiOwnerAutoMemoryPrivateEntry
          .replaceFirst('{aiId}', _profile)
          .replaceFirst('{memoryId}', id);

      // Anonymous and non-owner are refused.
      expect(
        (await call(
          'POST',
          confirmPath,
          body: {'expectedRevision': revision},
          actor: null,
        )).status,
        401,
      );
      expect(
        (await call(
          'POST',
          confirmPath,
          body: {'expectedRevision': revision},
          actor: _other,
        )).status,
        404,
      );
      expect((await call('GET', privatePath, actor: null)).status, 401);
      expect((await call('GET', privatePath, actor: _other)).status, 404);
      // The AI account itself is not an owner principal: its own token can never
      // confirm memory through the manager routes.
      expect((await call('GET', privatePath, actor: _ai)).status, 404);
      expect((await call('GET', listPath, actor: _ai)).status, 404);
      expect(
        (await call(
          'POST',
          confirmPath,
          body: {'expectedRevision': revision},
          actor: _ai,
        )).status,
        404,
      );

      // Strict bodies: extra fields, missing revision, bad revision are 400.
      for (final bad in [
        {'expectedRevision': revision, 'extra': true},
        <String, Object?>{},
        {'expectedRevision': -1},
        {'expectedRevision': '0'},
      ]) {
        expect((await call('POST', confirmPath, body: bad)).status, 400);
        expect((await call('POST', rejectPath, body: bad)).status, 400);
        expect((await call('POST', markPath, body: bad)).status, 400);
        expect((await call('DELETE', privateEntryPath, body: bad)).status, 400);
      }
      // A GET private list with a body or query is refused.
      expect((await call('GET', privatePath, body: {'a': 1})).status, 400);

      // Stale revision is a 409.
      expect(
        (await call(
          'POST',
          confirmPath,
          body: {'expectedRevision': revision + 9},
        )).status,
        409,
      );

      // Happy path: confirm returns the updated normal list.
      final confirmed = await call(
        'POST',
        confirmPath,
        body: {'expectedRevision': revision},
      );
      expect(confirmed.status, 200);
      final confirmedJson = confirmed.json! as Map<String, Object?>;
      expect(confirmedJson['revision'], revision + 1);
      expect(
        (confirmedJson['entries']! as List)
            .cast<Map<String, Object?>>()
            .single['status'],
        'active',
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
  late OwnerAutoMemory autoMemory;
  late OwnerAiDirectIncoming incoming;
  String? conversationId;

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp(
      'owner-auto-memory-layers-',
    );
    final clock = FakeClock(DateTime.utc(2026, 1, 1, 9));
    final f = _Fixture(directory, clock);
    f.db = await SqliteDatabase.open(
      '${directory.path}/memory.sqlite',
      migrations: _migrations,
    );
    f.cipher = AesGcmColumnCipher(List.filled(32, 7));
    f.autoMemory = OwnerAutoMemory(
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
      _ai,
      'Fixture',
    ]);
    await f.db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await f.db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);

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
    // The AI account gets its own device/token so tests can prove it is never
    // treated as an owner principal by the memory manager.
    final aiToken = base64UrlEncode(
      List.generate(16, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    f.tokens[_ai] = aiToken;
    final aiNow = clock.now();
    final aiExpires = aiNow
        .add(const Duration(days: 30))
        .millisecondsSinceEpoch;
    await f.db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
      '$_ai-device',
      _ai,
      'AI device',
      hash(aiToken),
      aiExpires,
      aiNow.millisecondsSinceEpoch,
    ]);
    await f.db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
      '$_ai-device',
      hash('refresh-$aiToken'),
      aiExpires,
    ]);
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

  Future<void> bind() async {
    await db.execute(
      '''INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities)
VALUES(?,?,?,?,?,?,?,?)''',
      [
        _owner,
        'provider-a',
        'Synthetic',
        'https://192.0.2.1/v1',
        'encrypted-key',
        'mask',
        1,
        '["chat"]',
      ],
    );
    await db.execute(
      '''INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model)
VALUES(?,?,?,?,?)''',
      [_owner, _profile, 'chat', 'provider-a', 'fixture-model'],
    );
  }

  Future<Map<String, Object?>> readSettings() async {
    final result = await autoMemory.readSettings(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> enable() async {
    final settings = await readSettings();
    final target = settings['target']! as Map;
    final result = await autoMemory.setEnabled(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      expectedRevision: settings['revision']! as int,
      enabled: true,
      expectedTargetToken: target['token']! as String,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> list() async {
    final result = await autoMemory.listEntries(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> listPrivate() async {
    final result = await autoMemory.listPrivate(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> confirm(String id, int revision) async {
    final result = await autoMemory.confirmEntry(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      memoryId: id,
      expectedRevision: revision,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> reject(String id, int revision) async {
    final result = await autoMemory.rejectEntry(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      memoryId: id,
      expectedRevision: revision,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> markPrivate(String id, int revision) async {
    final result = await autoMemory.markPrivate(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      memoryId: id,
      expectedRevision: revision,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<Map<String, Object?>> deletePrivate(String id, int revision) async {
    final result = await autoMemory.deletePrivateEntry(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      memoryId: id,
      expectedRevision: revision,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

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

  Future<void> capture(StoredMessage message) =>
      autoMemory.captureAccepted(message);

  Future<void> close() async {
    await db.close();
    cipher.dispose();
  }
}
