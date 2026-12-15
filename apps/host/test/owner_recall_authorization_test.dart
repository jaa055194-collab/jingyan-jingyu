import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/owner_recall_authorization.dart';
import 'package:jingyu_host/src/ai/memory/owner_recall_authorization_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_recall_preset_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_recall_authorization_module.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'recall-auth-owner';
const _other = 'recall-auth-other';
const _ai = 'recall-auth-ai';
const _profile = 'recall-auth-profile';
const _path = '/api/v1/ai-profiles/$_profile/owner-recall-authorization';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('default is disabled, revision 0 and reading writes no row', () async {
    final read = await f.service.settings(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value, {
      'revision': 0,
      'enabled': false,
      'preset': 'safe',
      'defaults': true,
      'updatedAt': null,
    });
    expect(
      await f.db.query('SELECT * FROM owner_recall_authorization'),
      isEmpty,
    );
  });

  test('the AI account id resolves to the same row', () async {
    await f.setEnabled(true);
    final byAccount = await f.service.settings(owner: _owner, aiId: _ai);
    expect(byAccount.isOk, isTrue, reason: byAccount.failureOrNull?.message);
    expect(byAccount.value['enabled'], true);
    expect(byAccount.value['revision'], 1);
  });

  test('settings are strict, CAS-bound and audited without body', () async {
    final router = Router();
    OwnerRecallAuthorizationModule(f.service, f.auth).mount(router);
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

    expect((await call('GET', _path, actor: null)).status, 401);
    expect((await call('GET', _path, actor: _other)).status, 404);
    expect((await call('GET', _path, body: {'a': 1})).status, 400);
    expect(
      (await call('PUT', _path, body: {'expectedRevision': 0})).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 0, 'enabled': 'yes'},
      )).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 0, 'enabled': true, 'preset': null},
      )).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 9, 'enabled': true},
      )).status,
      409,
    );

    final enabled = await call(
      'PUT',
      _path,
      body: {'expectedRevision': 0, 'enabled': true},
    );
    expect(enabled.status, 200);
    expect((enabled.json as Map)['enabled'], true);
    expect((enabled.json as Map)['preset'], 'safe');
    expect((enabled.json as Map)['revision'], 1);
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 0, 'enabled': false},
      )).status,
      409,
    );

    final audit = await f.db.query(
      "SELECT * FROM audit_log WHERE action='owner_recall_authorization.settings'",
    );
    expect(audit.length, 1);
    final meta = jsonDecode(audit.single['meta'] as String) as Map;
    expect(meta.keys.toSet(), {'enabled', 'preset', 'revision'});
    expect(meta['preset'], 'safe');
  });

  test(
    'legacy toggles preserve the selected preset after migration 638',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'recall-upgrade-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/host.sqlite';
      final legacy = await _Fixture.create(withPreset: false, path: path);
      await legacy.db.execute(
        'INSERT INTO owner_recall_authorization VALUES(?,?,?,?,?)',
        [_owner, _profile, 0, 1, legacy.clock.now().toIso8601String()],
      );
      await legacy.db.close();
      final db = await SqliteDatabase.open(
        path,
        migrations: _Fixture.migrations(),
      );
      addTearDown(db.close);
      final service = OwnerRecallAuthorization(
        database: db,
        clock: legacy.clock,
      );
      final router = Router();
      OwnerRecallAuthorizationModule(service, legacy.auth).mount(router);
      final pipeline = Pipeline(router: router, authenticate: legacy.auth);
      Future<HostResponse> call([Map<String, Object>? body]) => pipeline.handle(
        HostRequest(
          method: body == null ? 'GET' : 'PUT',
          path: _path,
          body: body,
          headers: {'authorization': 'Bearer ${legacy.tokens[_owner]}'},
        ),
      );

      expect(((await call()).json as Map)['preset'], 'safe');
      final selected = await call({
        'expectedRevision': 1,
        'enabled': true,
        'preset': 'balanced',
      });
      expect(selected.status, 200);
      final off = await call({'expectedRevision': 2, 'enabled': false});
      expect(off.status, 200);
      expect((off.json as Map)['enabled'], false);
      expect(((await call()).json as Map)['preset'], 'balanced');
      final audit = await db.query(
        "SELECT meta FROM audit_log WHERE action='owner_recall_authorization.settings' ORDER BY id DESC",
      );
      expect(jsonDecode(audit.first['meta'] as String), {
        'enabled': false,
        'preset': 'balanced',
        'revision': 3,
      });
      final reset = {'expectedRevision': 2, 'enabled': true, 'preset': 'safe'};
      expect((await call(reset)).status, 409);
      expect(((await call()).json as Map)['preset'], 'balanced');
      expect((await call({...reset, 'expectedRevision': 3})).status, 200);
      expect(((await call()).json as Map)['preset'], 'safe');
    },
  );

  test('recall stays denied until the switch is on', () async {
    expect(await f.authorized(), isFalse, reason: 'default is denied');
    await f.setEnabled(true);
    expect(await f.authorized(), isTrue);
    // Turning the switch off denies again. (The live grant, recipient and
    // revision are re-checked separately by the recall service's grant
    // verifier, so a revoked or re-bound grant stops recall on its own.)
    await f.setEnabled(false);
    expect(await f.authorized(), isFalse);
  });

  test('authorizing never writes memory', () async {
    await f.setEnabled(true);
    expect(await f.authorized(), isTrue);
    for (final table in [
      'owner_memory_notes',
      'owner_auto_memory_entries',
      'memory_embeddings',
      'memory_recall_log',
    ]) {
      final exists = await f.db.query(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      if (exists.isEmpty) continue;
      expect(await f.db.query('SELECT * FROM $table'), isEmpty);
    }
  });

  test('a pre-638 schema reads as safe and rejects writes clearly', () async {
    final legacy = await _Fixture.create(withPreset: false);
    addTearDown(legacy.db.close);

    final read = await legacy.service.settings(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value['preset'], 'safe');
    expect(read.value['defaults'], true);
    expect(read.value['enabled'], false);
    expect(
      await legacy.db.query('SELECT * FROM owner_recall_authorization'),
      isEmpty,
      reason: 'reading must never write a row',
    );

    final written = await legacy.service.settings(
      owner: _owner,
      aiId: _profile,
      write: (
        expectedRevision: 0,
        enabled: true,
        preset: RecallPreset.balanced,
      ),
    );
    expect(written.isErr, isTrue);
    expect(written.failureOrNull!.code, FailureCode.unavailable);
  });
}

final class _Fixture {
  _Fixture(this.db, this.clock, this.tokens);

  final SqliteDatabase db;
  final FakeClock clock;
  final Map<String, String> tokens;
  late OwnerRecallAuthorization service;
  late String conversationId;
  late int grantRevision;

  static List<Migration> migrations({bool withPreset = true}) => [
    ...allMigrations,
    ...accountsMigrations,
    aiIdentityMigration,
    ...modelsMigrations,
    bindingMigration,
    ...socialMigrations,
    friendshipMigration,
    privateConversationMigration,
    ownerAiDirectMigration,
    ownerRecallAuthorizationMigration,
    if (withPreset) ownerRecallPresetMigration,
  ];

  static Future<_Fixture> create({
    bool withPreset = true,
    String path = ':memory:',
  }) async {
    final db = await SqliteDatabase.open(
      path,
      migrations: migrations(withPreset: withPreset),
    );
    final clock = FakeClock(DateTime.utc(2026, 12, 14));
    final tokens = <String, String>{};

    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Fixture AI',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      tokens[actor] = token;
      final now = clock.now();
      final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        expires,
        now.millisecondsSinceEpoch,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        expires,
      ]);
    }

    final fixture = _Fixture(db, clock, tokens);
    fixture.service = OwnerRecallAuthorization(database: db, clock: clock);
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final opened = await consent.open(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: 0,
    );
    expect(opened.isOk, isTrue, reason: opened.failureOrNull?.message);
    fixture.conversationId = opened.value['conversationId']! as String;
    fixture.grantRevision = opened.value['revision']! as int;
    return fixture;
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

  Future<void> setEnabled(bool enabled, {RecallPreset preset = RecallPreset.safe}) async {
    final current = await service.settings(owner: _owner, aiId: _profile);
    final written = await service.settings(
      owner: _owner,
      aiId: _profile,
      write: (
        expectedRevision: current.value['revision']! as int,
        enabled: enabled,
        preset: preset,
      ),
    );
    expect(written.isOk, isTrue, reason: written.failureOrNull?.message);
  }

  Future<bool> authorized() => db.transaction(
    (tx) => service.isAuthorizedInTx(
      tx,
      ownerAccountId: _owner,
      aiProfileId: _profile,
    ),
  );
}
