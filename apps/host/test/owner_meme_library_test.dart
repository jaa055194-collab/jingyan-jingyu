import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/meme/owner_meme_library.dart';
import 'package:jingyu_host/src/ai/meme/owner_meme_library_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'meme-owner';
const _other = 'meme-other';
const _ai = 'meme-ai';
const _profile = 'meme-profile';
const _base = '/api/v1/ai-profiles/$_profile/meme';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('the library is owner-only, strict and default off', () async {
    expect((await f.call('GET', _base, actor: null)).status, 401);
    expect((await f.call('GET', _base, actor: _other)).status, 404);
    expect((await f.call('GET', '/api/v1/ai-profiles/missing/meme')).status, 404);
    expect(
      (await f.call('PUT', '$_base/m-1', body: const {'enabled': true})).status,
      400,
    );
    expect((await f.call('GET', _base)).headers['Cache-Control'], 'no-store');

    final empty = await f.call('GET', _base);
    expect(((empty.json as Map)['items'] as List), isEmpty);
    final candidates = await f.call('GET', '$_base/candidates');
    expect(((candidates.json as Map)['candidates'] as List), isEmpty);
  });

  test('enabling a meme is CAS bound and stays per AI', () async {
    await f.addMeme('m-1');
    final wrong = await f.call(
      'PUT',
      '$_base/m-1',
      body: const {'enabled': true, 'expectedRevision': 3},
    );
    expect(wrong.status, 409);

    final ok = await f.call(
      'PUT',
      '$_base/m-1',
      body: const {'enabled': true, 'expectedRevision': 0},
    );
    expect(ok.status, 200);
    expect((ok.json as Map)['enabled'], isTrue);
    expect((ok.json as Map)['revision'], 1);

    final list = await f.call('GET', _base);
    final item = ((list.json as Map)['items'] as List)
        .cast<Map<String, Object?>>()
        .single;
    expect(item['enabled'], isTrue);
    expect(item['triggerTerms'], '桂花, 秋天');
    expect(item['responseTemplate'], '你说过喜欢桂花。');
    expect((await f.call('GET', '$_base/missing')).status, 404);
  });

  test('candidates respect cooldown, the daily cap and noreply pauses',
      () async {
    await f.addMeme('m-1', enabled: true);
    await f.addMeme('m-2', enabled: true);

    final first = await f.call('GET', '$_base/candidates');
    expect(((first.json as Map)['candidates'] as List).length, 2);

    final used = await f.call('POST', '$_base/m-1/used', body: const {});
    expect(used.status, 200);
    final afterUse = await f.call('GET', '$_base/candidates');
    final candidates = ((afterUse.json as Map)['candidates'] as List)
        .cast<Map<String, Object?>>();
    expect(candidates.length, 1);
    expect(candidates.single['memeId'], 'm-2');
    final items = ((afterUse.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    final cooled = items.firstWhere((item) => item['memeId'] == 'm-1');
    expect(cooled['reason'], 'cooldown');
    expect(cooled['nextEligibleAt'], isA<String>());

    await f.call('POST', '$_base/m-2/used', body: const {});
    final capped = await f.call('GET', '$_base/candidates');
    expect(((capped.json as Map)['candidates'] as List), isEmpty);
    expect((capped.json as Map)['dailyUses'], 2);
    expect((capped.json as Map)['dailyCap'], OwnerMemeLibrary.dailyCap);

    await f.installNoreplyTable();
    await f.db.execute(
      'INSERT INTO owner_noreply_items'
      '(owner_id,ai_profile_id,source_kind,item_id,delivered_count,unanswered_streak,paused,pause_reason,updated_at)'
      " VALUES(?,?,'owner_model_proactive','m-1',2,2,1,'two_unanswered','2026-01-01T00:00:00.000Z')",
      [_owner, _profile],
    );
    final paused = await f.call('GET', '$_base/candidates');
    final pausedItems = ((paused.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    expect(
      pausedItems.firstWhere((item) => item['memeId'] == 'm-1')['reason'],
      'paused_unanswered',
    );
  });

  test('the read path writes nothing', () async {
    await f.addMeme('m-1', enabled: true);
    final before = await f.counts();
    await f.call('GET', _base);
    await f.call('GET', '$_base/candidates');
    expect(await f.counts(), before);
  });
}

final class _Fixture {
  _Fixture(this.db, this.tokens);
  final SqliteDatabase db;
  final Map<String, String> tokens;
  late OwnerMemeLibraryModule module;
  late Pipeline pipeline;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    final tokens = <String, String>{};
    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Meme AI',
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
      const now = 1767225600000;
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        now + 2592000000,
        now,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        now + 2592000000,
      ]);
    }

    final fixture = _Fixture(db, tokens);
    fixture.module = OwnerMemeLibraryModule(
      OwnerMemeLibrary(database: db, clock: FakeClock(DateTime.utc(2026, 1, 2))),
      fixture.auth,
    );
    final router = Router();
    fixture.module.mount(router);
    fixture.pipeline = Pipeline(router: router, authenticate: fixture.auth);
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

  Future<void> addMeme(String id, {bool enabled = false}) async {
    await db.execute(
      '''INSERT INTO owner_meme_library
(id,owner_id,ai_profile_id,trigger_terms,semantic_description,response_template,
 source_at,enabled,revision,cooldown_minutes,last_used_at,created_at,updated_at)
VALUES(?,?,?,?,?,?,?,?,0,?,NULL,?,?)''',
      [
        id,
        _owner,
        _profile,
        '桂花, 秋天',
        '用户喜欢桂花',
        '你说过喜欢桂花。',
        '2026-01-01T00:00:00.000Z',
        enabled ? 1 : 0,
        OwnerMemeLibrary.defaultCooldownMinutes,
        '2026-01-01T00:00:00.000Z',
        '2026-01-01T00:00:00.000Z',
      ],
    );
  }

  Future<void> installNoreplyTable() async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS owner_noreply_items (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  source_kind TEXT NOT NULL,
  item_id TEXT NOT NULL,
  delivered_count INTEGER NOT NULL DEFAULT 0,
  unanswered_streak INTEGER NOT NULL DEFAULT 0,
  paused INTEGER NOT NULL DEFAULT 0,
  pause_reason TEXT,
  last_delivered_at TEXT,
  last_response_at TEXT,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id,source_kind,item_id)
)''');
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String? actor = _owner,
  }) {
    final uri = Uri.parse(path);
    return pipeline.handle(
      HostRequest(
        method: method,
        path: uri.path,
        query: uri.queryParameters,
        body: body,
        headers: {
          if (actor != null) 'authorization': 'Bearer ${tokens[actor]}',
        },
      ),
    );
  }

  Future<Map<String, int>> counts() async {
    Future<int> count(String table) async =>
        (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;
    return {
      'library': await count('owner_meme_library'),
      'uses': await count('owner_meme_uses'),
      'audit': await count('audit_log'),
    };
  }
}
