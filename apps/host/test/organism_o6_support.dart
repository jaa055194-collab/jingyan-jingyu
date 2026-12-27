/// 有机体 O6 测试公共夹具（非测试文件）。
///
/// 真实 SQLite（`defaultMigrationPlan`）+ 固定时钟 + 真实 `OwnerAiDirectConsent`
/// 授权 + 组合根的真实授权适配器（与 `OrganismModule` 在 `jingyu_host.dart` 的
/// 装配一致）。零模型/网络/计费调用。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/organism/organism_action_preference_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_instance_service.dart';
import 'package:jingyu_host/src/ai/organism/organism_state_head_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_storage_upgrade.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/composition/organism_modules.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const String o6Owner = 'o6-owner';
const String o6Ai = 'o6-ai';
const String o6Profile = 'o6-profile';
const String o6OwnerB = 'o6-owner-b';
const String o6AiB = 'o6-ai-b';
const String o6ProfileB = 'o6-profile-b';

final DateTime o6Start = DateTime.utc(2026, 12, 27, 6);

final class O6Harness {
  O6Harness._(this.dir, this.db, this.clock, this.authorization, this.upgrade)
    : instances = SqliteOrganismInstanceService(
        database: db,
        clock: clock,
        authorization: authorization,
      ),
      heads = SqliteOrganismStateHeadStore(
        database: db,
        clock: clock,
        authorization: authorization,
      ),
      preferences = SqliteOrganismActionPreferenceStore(
        database: db,
        clock: clock,
        authorization: authorization,
      );

  final Directory dir;
  final SqliteDatabase db;
  final FakeClock clock;
  final HostOrganismAuthorization authorization;
  final OrganismStorageUpgradeService upgrade;
  final SqliteOrganismInstanceService instances;
  final SqliteOrganismStateHeadStore heads;
  final SqliteOrganismActionPreferenceStore preferences;

  String get dbPath => '${dir.path}/host.sqlite';

  static Future<O6Harness> open({String? dirPath}) async {
    final dir = dirPath == null
        ? await Directory.systemTemp.createTemp('o6-store-')
        : Directory(dirPath);
    await dir.create(recursive: true);
    final db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: List.from(defaultMigrationPlan()),
    );
    final clock = FakeClock(o6Start);
    const auth = HostOrganismAuthorization();
    final upgrade = SqliteOrganismStorageUpgradeService(
      database: db,
      clock: clock,
      authorization: auth,
      batchSize: 4,
    );
    return O6Harness._(dir, db, clock, auth, upgrade);
  }

  Future<void> dispose() async {
    await db.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<void> seedAccount(String id, String kind) => db.execute(
    'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, kind == 'ai' ? null : 'fixture'],
  );

  Future<void> seedAi({
    required String owner,
    required String ai,
    required String profile,
  }) async {
    await seedAccount(owner, 'human');
    await seedAccount(ai, 'ai');
    await db.execute('INSERT OR IGNORE INTO ai_operator VALUES (?, ?)', [
      ai,
      owner,
    ]);
    await db.execute('INSERT OR IGNORE INTO ai_profile VALUES (?, ?)', [
      profile,
      ai,
    ]);
  }

  Future<void> seedDefaultInstance() =>
      seedAi(owner: o6Owner, ai: o6Ai, profile: o6Profile);

  Future<void> seedSecondInstance() =>
      seedAi(owner: o6OwnerB, ai: o6AiB, profile: o6ProfileB);

  OwnerAiDirectConsent get consent =>
      OwnerAiDirectConsent(database: db, clock: clock);

  Future<int> openGrant({
    String owner = o6Owner,
    String profile = o6Profile,
    required int expectedRevision,
  }) async {
    final result = await consent.open(
      ownerId: owner,
      aiProfileId: profile,
      expectedRevision: expectedRevision,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['revision']! as int;
  }

  Future<int> revokeGrant({
    String owner = o6Owner,
    String profile = o6Profile,
    required int expectedRevision,
  }) async {
    final result = await consent.revoke(
      ownerId: owner,
      aiProfileId: profile,
      expectedRevision: expectedRevision,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['revision']! as int;
  }

  Future<void> seedPersonaHistory({
    String owner = o6Owner,
    String profile = o6Profile,
    required String kind,
    required int version,
    int? lockedBefore,
    int lockedAfter = 0,
  }) async {
    await db.execute(
      'INSERT OR IGNORE INTO persona_cards '
      '(ai_profile_id, owner_id, version, locked, encrypted_card) '
      'VALUES (?, ?, ?, ?, ?)',
      [profile, owner, version, lockedAfter, 'cipher-$version'],
    );
    await db.execute(
      'INSERT INTO persona_history (id, owner_id, ai_profile_id, version, kind, '
      'actor_id, at, locked_before, locked_after, encrypted_before, '
      'encrypted_after, encrypted_diff, encrypted_reason, encrypted_evidence) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        'ph-$profile-$version-$kind',
        owner,
        profile,
        version,
        kind,
        owner,
        o6Start.toIso8601String(),
        lockedBefore,
        lockedAfter,
        'b',
        'a',
        'd',
        'r',
        'e',
      ],
    );
  }

  Future<OrganismEvent> recordLedgerEvent({
    String owner = o6Owner,
    String profile = o6Profile,
    int authEpoch = 1,
    String sourceId = 'ev-1',
  }) async {
    final store = OrganismEventStore(database: db, clock: clock);
    final result = await store.recordEvent(
      ownerId: owner,
      aiProfileId: profile,
      sourceDomain: 'owner_message',
      stableSourceId: sourceId,
      sourceRevision: 1,
      kind: 'message',
      occurredAt: clock.now(),
      evidenceLevel: 'owner_private',
      audience: 'owner_private',
      authEpoch: authEpoch,
      payload: const <String, Object?>{'ref': 'm1'},
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value.event;
  }

  Future<int> tableCount(String table) async {
    final rows = await db.query('SELECT COUNT(*) AS c FROM $table');
    return (rows.single['c']! as num).toInt();
  }

  Future<int> evidenceCountFor(String kind) async {
    final rows = await db.query(
      'SELECT COUNT(*) AS c FROM evidence_outbox WHERE kind = ?',
      [kind],
    );
    return (rows.single['c']! as num).toInt();
  }
}
