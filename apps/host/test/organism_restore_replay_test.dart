/// 有机体 O6：撤权证据与旧备份恢复重放的真实端到端验收。
///
/// 使用 e2_restore_support 的真实 SQLite/证据日志/快照/恢复夹具：
/// 真实触发器写 `evidence_outbox` → 同步到独立证据日志 → VACUUM INTO 快照 →
/// 真实 `RestoreVerifyService` 恢复 + 最终断言 + verified.json。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/src/ai/organism/organism_action_preference_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_instance_service.dart';
import 'package:jingyu_host/src/ai/organism/organism_state_head_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_storage_upgrade.dart';
import 'package:jingyu_host/src/composition/organism_modules.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/evidence_outbox.dart';
import 'package:jingyu_host/src/lifecycle/restore_replay.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:test/test.dart';

import 'e2_restore_support.dart';

const String o6OwnerR = 'o6-owner-r';
const String o6ProfileR = 'o6-profile-r';
const String o6AiR = 'o6-ai-r';
const String o6ProfileR2 = 'o6-profile-r2';
const String o6AiR2 = 'o6-ai-r2';

Future<void> _seedInstance(
  E2RestoreHarness h, {
  required String profileId,
  required String aiAccountId,
}) async {
  final existing = await h.fixture.database.query(
    'SELECT 1 FROM account WHERE id = ?',
    [o6OwnerR],
  );
  if (existing.isEmpty) {
    await seedAccount(h.fixture, id: o6OwnerR, kind: 'human');
  }
  await seedAiProfile(
    h.fixture,
    profileId: profileId,
    aiAccountId: aiAccountId,
  );
  await h.fixture.database.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [aiAccountId, o6OwnerR],
  );
}

class _Live {
  _Live(this.h)
    : auth = const HostOrganismAuthorization(),
      clock = h.fixture.clock {
    instances = SqliteOrganismInstanceService(
      database: h.fixture.database,
      clock: clock,
      authorization: auth,
    );
    heads = SqliteOrganismStateHeadStore(
      database: h.fixture.database,
      clock: clock,
      authorization: auth,
    );
    preferences = SqliteOrganismActionPreferenceStore(
      database: h.fixture.database,
      clock: clock,
      authorization: auth,
    );
    upgrade = SqliteOrganismStorageUpgradeService(
      database: h.fixture.database,
      clock: clock,
      authorization: auth,
      batchSize: 4,
    );
  }

  final E2RestoreHarness h;
  final HostOrganismAuthorization auth;
  final FakeClock clock;
  late final OrganismInstanceService instances;
  late final OrganismStateHeadStore heads;
  late final OrganismActionPreferenceStore preferences;
  late final OrganismStorageUpgradeService upgrade;

  OwnerAiDirectConsent get consent =>
      OwnerAiDirectConsent(database: h.fixture.database, clock: clock);

  Future<int> openGrant(String profile) async {
    final result = await consent.open(
      ownerId: o6OwnerR,
      aiProfileId: profile,
      expectedRevision: 0,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['revision']! as int;
  }

  Future<void> writePref(
    String profile,
    String action,
    Preference value, {
    required int expectedRevision,
  }) async {
    final epoch = (await heads.authorization(
      ownerId: o6OwnerR,
      aiProfileId: profile,
    )).authEpoch;
    final result = await preferences.write(
      ownerId: o6OwnerR,
      aiProfileId: profile,
      actionId: action,
      scopeId: 'owner_private',
      preference: value,
      expectedRevision: expectedRevision,
      expectedAuthEpoch: epoch,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<void> initHead(String profile) async {
    final result = await instances.initializeInstance(
      ownerId: o6OwnerR,
      aiProfileId: profile,
      requestId: 'init-$profile',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }
}

String _readPreference(
  String dbPath,
  String owner,
  String profile,
  String action,
) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    final rows = db.select(
      'SELECT preference, revision, auth_epoch FROM ai_action_preferences '
      'WHERE owner_id = ? AND ai_profile_id = ? AND action_id = ?',
      [owner, profile, action],
    );
    if (rows.isEmpty) return '';
    return '${rows.single['preference']}@r${rows.single['revision']}';
  } finally {
    db.close();
  }
}

Map<String, Object?> _readGrant(String dbPath, String owner, String profile) {
  final db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
  try {
    final rows = db.select(
      'SELECT enabled, revision FROM owner_ai_direct_grants '
      'WHERE owner_account_id = ? AND ai_profile_id = ?',
      [owner, profile],
    );
    if (rows.isEmpty) return const {'enabled': -1, 'revision': -1};
    return {
      'enabled': rows.single['enabled'] as int,
      'revision': rows.single['revision'] as int,
    };
  } finally {
    db.close();
  }
}

Future<void> main() async {
  late E2RestoreHarness h;
  late _Live live;
  late E2SnapshotArtifact t0;
  late int epochBefore;
  late int epochAfterRevoke;
  late int headAfterRevoke;
  late List<EvidenceEvent> events;
  late String workDir;

  setUpAll(() async {
    h = await E2RestoreHarness.create();
    live = _Live(h);
    await _seedInstance(h, profileId: o6ProfileR, aiAccountId: o6AiR);
    await _seedInstance(h, profileId: o6ProfileR2, aiAccountId: o6AiR2);
    await live.initHead(o6ProfileR);
    await live.initHead(o6ProfileR2);
    epochBefore = await live.openGrant(o6ProfileR);
    await live.openGrant(o6ProfileR2);

    // 快照前：两个实例的 voice.read 与 world.sit 均为 allow。
    for (final profile in [o6ProfileR, o6ProfileR2]) {
      await live.writePref(
        profile,
        'voice.read',
        Preference.allow,
        expectedRevision: 0,
      );
      await live.writePref(
        profile,
        'world.sit',
        Preference.allow,
        expectedRevision: 0,
      );
    }
    t0 = await buildE2Snapshot(h, snapshotId: 'o6-before-revoke');

    // 快照后（同一授权代次内）收紧偏好：disabled 与 ask。
    await live.writePref(
      o6ProfileR,
      'voice.read',
      Preference.disabled,
      expectedRevision: 1,
    );
    await live.writePref(
      o6ProfileR,
      'world.sit',
      Preference.ask,
      expectedRevision: 1,
    );
    // 第二个实例只收紧一个动作，用于验证「allow→disabled」也有效。
    await live.writePref(
      o6ProfileR2,
      'voice.read',
      Preference.disabled,
      expectedRevision: 1,
    );

    // 显式撤权（owner 本人 revoke，触发 O6 直连授权撤权证据）。
    final revoked = await live.consent.revoke(
      ownerId: o6OwnerR,
      aiProfileId: o6ProfileR,
      expectedRevision: epochBefore,
    );
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    epochAfterRevoke = revoked.value['revision']! as int;

    // 既有 307 触发器造成的授权失效：拉黑关系插入 account_blocks。
    await h.fixture.database.execute(
      'INSERT INTO account_blocks (blocker, target, created_at) VALUES (?, ?, ?)',
      [o6OwnerR, o6AiR2, h.now.millisecondsSinceEpoch],
    );

    headAfterRevoke = await syncEvidence(h);
    events = readEvidenceEvents(
      evidenceDir: h.evidenceDir,
      afterSeq: t0.evidenceSeq,
    );
    expect(
      events.where((e) => e.kind == EvidenceKind.organismGrantRevoked).length,
      greaterThanOrEqualTo(2),
      reason: '显式撤权与拉黑触发的撤权都必须进入独立证据日志',
    );
    expect(
      events.where((e) => e.kind == EvidenceKind.organismActionRevoked).length,
      3,
      reason: '三次偏好收紧各留一条证据',
    );

    workDir = '${h.fixture.root.path}/restore-o6';
  });

  tearDownAll(() async {
    await h.dispose();
  });

  test('快照后收紧的偏好与撤权在恢复后不被复活，verified 落盘', () async {
    final report = await restoreSnapshot(h, t0, workDir: workDir);
    expect(
      report.outcome,
      RestoreOutcome.verified,
      reason: '${report.failureReason} ${report.steps}',
    );
    final dbPath = '$workDir/host.sqlite';

    // voice.read: allow→disabled（revision>=2）；world.sit: allow→ask（revision>=2）。
    expect(
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'voice.read'),
      startsWith('disabled'),
    );
    expect(
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'world.sit'),
      startsWith('ask'),
    );
    expect(
      _readPreference(dbPath, o6OwnerR, o6ProfileR2, 'voice.read'),
      startsWith('disabled'),
    );
    // 快照后的偏好修订必须 >= 恢复证据里的修订，不得退回 allow@r1。
    expect(
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'voice.read'),
      isNot(contains('r1')),
    );

    final grant = _readGrant(dbPath, o6OwnerR, o6ProfileR);
    expect(grant['enabled'], 0, reason: '恢复后直连授权必须保持失效');
    expect((grant['revision'] as int), greaterThanOrEqualTo(epochAfterRevoke));

    final grant2 = _readGrant(dbPath, o6OwnerR, o6ProfileR2);
    expect(grant2['enabled'], 0, reason: '拉黑导致的授权失效也必须重放为失效');
    expect((grant2['revision'] as int), greaterThanOrEqualTo(epochBefore + 1));

    // 三个 head 均已按当前规则保留（O6 状态/游标只重建，不复活旧授权）。
    expect(File('$workDir/verified.json').existsSync(), isTrue);
  });

  test('对同一恢复库重复重放幂等，且偏好/授权状态不再变化', () async {
    final dbPath = '$workDir/host.sqlite';
    final before = [
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'voice.read'),
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'world.sit'),
      _readGrant(dbPath, o6OwnerR, o6ProfileR),
    ];
    final replay = RestoreEvidenceReplay(now: () => h.now);
    final counts = await replay.replay(
      restoredDatabasePath: dbPath,
      mediaDir: '$workDir/media',
      vrmDir: '$workDir/vrm',
      snapshotEvidenceSeq: t0.evidenceSeq,
      evidenceHeadSeq: headAfterRevoke,
      events: events,
    );
    expect(counts.organismGrantRevocations, 0, reason: '第二次重放不应再收紧已收紧的行');
    expect(counts.organismActionTightenings, 0);
    final after = [
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'voice.read'),
      _readPreference(dbPath, o6OwnerR, o6ProfileR, 'world.sit'),
      _readGrant(dbPath, o6OwnerR, o6ProfileR),
    ];
    expect(after[0], before[0]);
    expect(after[1], before[1]);
    expect(after[2], before[2]);
  });

  test('乱序与重复 seq 的证据列表 fail closed', () async {
    final dbPath = '$workDir/host.sqlite';
    final replay = RestoreEvidenceReplay(now: () => h.now);
    Future<RestoreReplayCounts> run(List<EvidenceEvent> list) => replay.replay(
      restoredDatabasePath: dbPath,
      mediaDir: '$workDir/media',
      vrmDir: '$workDir/vrm',
      snapshotEvidenceSeq: t0.evidenceSeq,
      evidenceHeadSeq: headAfterRevoke,
      events: list,
    );

    await expectLater(
      () => run(events.reversed.toList()),
      throwsA(isA<RestoreReplayFailure>()),
    );
    final duplicated = [...events, events.last];
    await expectLater(
      () => run(duplicated),
      throwsA(isA<RestoreReplayFailure>()),
    );
  });

  test('尾部证据缺失 fail closed（不得静默 verified）', () async {
    final dbPath = '$workDir/host.sqlite';
    final replay = RestoreEvidenceReplay(now: () => h.now);
    await expectLater(
      () => replay.replay(
        restoredDatabasePath: dbPath,
        mediaDir: '$workDir/media',
        vrmDir: '$workDir/vrm',
        snapshotEvidenceSeq: t0.evidenceSeq,
        evidenceHeadSeq: headAfterRevoke,
        events: events.sublist(0, events.length - 1),
      ),
      throwsA(isA<RestoreReplayFailure>()),
    );
  });

  test('旧快照缺少 O6 表但有 O6 撤权证据 → 不写 verified（只读待核）', () async {
    // 构造去表变体：去掉 O6 三张表，保留 O6 撤权证据。
    final variant = await buildVariantArchive(
      t0,
      'o6-missing-tables',
      mutate: (dir) {
        final db = sqlite3.sqlite3.open('${dir.path}/host.sqlite');
        try {
          for (final table in [
            'ai_state_heads',
            'ai_instance_init_receipts',
            'ai_action_preferences',
          ]) {
            db.execute('DROP TABLE IF EXISTS $table');
          }
        } finally {
          db.close();
        }
      },
    );
    final work = '${h.fixture.root.path}/restore-o6-missing-tables';
    final report = await restoreArchive(
      h,
      archivePath: variant.archivePath,
      expectedSha256: variant.sha256,
      snapshotId: 'o6-before-revoke',
      evidenceSeq: t0.evidenceSeq,
      workDir: work,
    );
    expect(report.outcome, isNot(RestoreOutcome.verified));
    expect(File('$work/verified.json').existsSync(), isFalse);
  });

  test('validateEvidenceEvent 覆盖两类 O6 撤权证据并拒绝放宽', () {
    expect(
      validateEvidenceEvent(
        EvidenceKind.organismGrantRevoked,
        '{"owner_id":"o","ai_profile_id":"p","auth_epoch":3}',
      ),
      isNull,
    );
    expect(
      validateEvidenceEvent(
        EvidenceKind.organismActionRevoked,
        '{"owner_id":"o","ai_profile_id":"p","action_id":"voice.read","scope_id":"s","preference":"disabled","revision":2,"auth_epoch":1}',
      ),
      isNull,
    );
    expect(
      validateEvidenceEvent(
        EvidenceKind.organismActionRevoked,
        '{"owner_id":"o","ai_profile_id":"p","action_id":"voice.read","scope_id":"s","preference":"allow","revision":2,"auth_epoch":1}',
      )?.reason,
      'organism_action_revoked_preference',
      reason: '证据只收紧，不能把 allow 写进撤权证据',
    );
    expect(
      validateEvidenceEvent(
        EvidenceKind.organismGrantRevoked,
        '{"owner_id":"o","ai_profile_id":"p","auth_epoch":-1}',
      )?.reason,
      'organism_grant_revoked_fields',
    );
    expect(validateEvidenceEvent('unknown_kind', '{}')?.reason, 'unknown_kind');
  });
}
