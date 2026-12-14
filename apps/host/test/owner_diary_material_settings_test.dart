import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/owner_diary_material_migration.dart';
import 'package:jingyu_host/src/ai/companion/owner_diary_material_settings.dart';
import 'package:jingyu_host/src/ai/companion/owner_diary_material_settings_module.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'diary-material-owner';
const _other = 'diary-material-other';
const _ai = 'diary-material-ai';
const _profile = 'diary-material-profile';
const _path = '/api/v1/ai-profiles/$_profile/owner-diary-material';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('both switches default to off and reading writes no row', () async {
    final read = await f.service.settings(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value, {
      'revision': 0,
      'readItinerary': false,
      'readChat': false,
      'defaults': true,
      'updatedAt': null,
    });
    expect(
      await f.db.query('SELECT * FROM owner_diary_material_settings'),
      isEmpty,
    );
    final switches = await f.service.switchesFor(
      owner: _owner,
      aiProfileId: _profile,
    );
    expect(switches.readItinerary, isFalse);
    expect(switches.readChat, isFalse);
  });

  test('the two switches are independent and the AI account id resolves', () async {
    await f.write(readItinerary: true, readChat: false);
    final byAccount = await f.service.settings(owner: _owner, aiId: _ai);
    expect(byAccount.isOk, isTrue, reason: byAccount.failureOrNull?.message);
    expect(byAccount.value['readItinerary'], true);
    expect(byAccount.value['readChat'], false);
    expect(byAccount.value['revision'], 1);
    await f.write(readItinerary: false, readChat: true);
    final again = await f.service.settings(owner: _owner, aiId: _profile);
    expect(again.value['readItinerary'], false);
    expect(again.value['readChat'], true);
    expect(again.value['revision'], 2);
    final switches = await f.service.switchesFor(
      owner: _owner,
      aiProfileId: _profile,
    );
    expect(switches.readItinerary, isFalse);
    expect(switches.readChat, isTrue);
  });

  test('settings are strict, CAS-bound and audited without body', () async {
    final router = Router();
    OwnerDiaryMaterialSettingsModule(f.service, f.auth).mount(router);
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
        body: {'expectedRevision': 0, 'readItinerary': true},
      )).status,
      400,
      reason: 'both switches are required and nothing else is accepted',
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {
          'expectedRevision': 0,
          'readItinerary': true,
          'readChat': 'yes',
        },
      )).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {
          'expectedRevision': 9,
          'readItinerary': true,
          'readChat': true,
        },
      )).status,
      409,
    );

    final enabled = await call(
      'PUT',
      _path,
      body: {'expectedRevision': 0, 'readItinerary': true, 'readChat': true},
    );
    expect(enabled.status, 200);
    expect((enabled.json as Map)['readChat'], true);
    expect((enabled.json as Map)['revision'], 1);
    expect(
      (await call(
        'PUT',
        _path,
        body: {
          'expectedRevision': 0,
          'readItinerary': false,
          'readChat': false,
        },
      )).status,
      409,
    );

    final audit = await f.db.query(
      "SELECT * FROM audit_log WHERE action='owner_diary_material.settings'",
    );
    expect(audit.length, 1);
    final meta = jsonDecode(audit.single['meta'] as String) as Map;
    expect(meta.keys.toSet(), {'readItinerary', 'readChat', 'revision'});
  });

  test('a pre-639 schema reads as both off and rejects writes clearly', () async {
    final legacy = await _Fixture.create(withTable: false);
    addTearDown(legacy.db.close);

    final read = await legacy.service.settings(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value['readItinerary'], false);
    expect(read.value['readChat'], false);
    expect(read.value['defaults'], true);
    final switches = await legacy.service.switchesFor(
      owner: _owner,
      aiProfileId: _profile,
    );
    expect(switches.readItinerary, isFalse);
    expect(switches.readChat, isFalse);

    final written = await legacy.service.settings(
      owner: _owner,
      aiId: _profile,
      write: (
        expectedRevision: 0,
        readItinerary: true,
        readChat: true,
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
  late OwnerDiaryMaterialSettings service;

  static Future<_Fixture> create({bool withTable = true}) async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...modelsMigrations,
        bindingMigration,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        if (withTable) ownerDiaryMaterialMigration,
      ],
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
    fixture.service = OwnerDiaryMaterialSettings(database: db, clock: clock);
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

  Future<void> write({
    required bool readItinerary,
    required bool readChat,
  }) async {
    final current = await service.settings(owner: _owner, aiId: _profile);
    final written = await service.settings(
      owner: _owner,
      aiId: _profile,
      write: (
        expectedRevision: current.value['revision']! as int,
        readItinerary: readItinerary,
        readChat: readChat,
      ),
    );
    expect(written.isOk, isTrue, reason: written.failureOrNull?.message);
  }
}
