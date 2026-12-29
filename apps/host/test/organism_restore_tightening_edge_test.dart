/// O6 撤权/恢复边界：首次禁用、重复开启授权与离开清理的证据不得丢失或复活。
library;

import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/src/ai/organism/organism_action_preference_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_state_head_store.dart';
import 'package:jingyu_host/src/composition/organism_modules.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/evidence_outbox.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:test/test.dart';

import 'e2_restore_support.dart';

const _owner = 'o6-edge-owner';
const _profile = 'o6-edge-profile';
const _ai = 'o6-edge-ai';

final class _EdgeFixture {
  _EdgeFixture(this.h)
    : preferences = SqliteOrganismActionPreferenceStore(
        database: h.fixture.database,
        clock: h.fixture.clock,
        authorization: const HostOrganismAuthorization(),
      ),
      heads = SqliteOrganismStateHeadStore(
        database: h.fixture.database,
        clock: h.fixture.clock,
        authorization: const HostOrganismAuthorization(),
      ),
      consent = OwnerAiDirectConsent(
        database: h.fixture.database,
        clock: h.fixture.clock,
      );

  final E2RestoreHarness h;
  final SqliteOrganismActionPreferenceStore preferences;
  final SqliteOrganismStateHeadStore heads;
  final OwnerAiDirectConsent consent;

  static Future<_EdgeFixture> create() async {
    final h = await E2RestoreHarness.create();
    final f = _EdgeFixture(h);
    await seedAccount(h.fixture, id: _owner, kind: 'human');
    await seedAccount(h.fixture, id: 'o6-edge-admin', admin: true);
    await seedAiProfile(h.fixture, profileId: _profile, aiAccountId: _ai);
    await h.fixture.database.execute(
      'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
      [_ai, _owner],
    );
    return f;
  }

  Future<int> open({int expectedRevision = 0}) async {
    final result = await consent.open(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: expectedRevision,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['revision']! as int;
  }

  Future<void> write(Preference value, {required int expectedRevision}) async {
    final epoch = (await heads.authorization(
      ownerId: _owner,
      aiProfileId: _profile,
    )).authEpoch;
    final result = await preferences.write(
      ownerId: _owner,
      aiProfileId: _profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: value,
      expectedRevision: expectedRevision,
      expectedAuthEpoch: epoch,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<E2SnapshotArtifact> snapshot(String id) =>
      buildE2Snapshot(h, snapshotId: id);

  Future<void> sync() => syncEvidence(h);

  List<EvidenceEvent> eventsAfter(E2SnapshotArtifact t0) =>
      readEvidenceEvents(evidenceDir: h.evidenceDir, afterSeq: t0.evidenceSeq);
}

String _preference(String dbPath) {
  final rows = rawRows(
    dbPath,
    'SELECT preference, revision, auth_epoch FROM ai_action_preferences '
    'WHERE owner_id = ? AND ai_profile_id = ? AND action_id = ? AND scope_id = ?',
    [_owner, _profile, 'voice.read', 'owner_private'],
  );
  if (rows.isEmpty) return '';
  final row = rows.single;
  return '${row['preference']}@r${row['revision']}@e${row['auth_epoch']}';
}

void main() {
  test('首次 disabled 写入也留证，恢复后保持 ownerDisabled', () async {
    final f = await _EdgeFixture.create();
    try {
      await f.open();
      final t0 = await f.snapshot('o6-initial-disabled');
      await f.write(Preference.disabled, expectedRevision: 0);
      await f.sync();

      expect(
        f
            .eventsAfter(t0)
            .where((event) => event.kind == EvidenceKind.organismActionRevoked)
            .length,
        1,
        reason: 'INSERT disabled 必须与 UPDATE 收紧一样留撤权证据',
      );
      final work = '${f.h.fixture.root.path}/restore-initial-disabled';
      final report = await restoreSnapshot(f.h, t0, workDir: work);
      expect(
        report.outcome,
        RestoreOutcome.verified,
        reason: '${report.failureReason} ${report.steps}',
      );
      expect(_preference('$work/host.sqlite'), 'disabled@r1@e1');
    } finally {
      await f.h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('重复开启已启用授权后，旧快照恢复不得复活 allow', () async {
    final f = await _EdgeFixture.create();
    try {
      final firstEpoch = await f.open();
      await f.write(Preference.allow, expectedRevision: 0);
      final t0 = await f.snapshot('o6-reopen-enabled');
      final secondEpoch = await f.open(expectedRevision: firstEpoch);
      expect(secondEpoch, greaterThan(firstEpoch));
      await f.sync();

      expect(
        f
            .eventsAfter(t0)
            .where((event) => event.kind == EvidenceKind.organismActionRevoked)
            .length,
        1,
        reason: '授权代次递增必须记录 allow→ask 的失效证据',
      );
      final work = '${f.h.fixture.root.path}/restore-reopen-enabled';
      final report = await restoreSnapshot(f.h, t0, workDir: work);
      expect(
        report.outcome,
        RestoreOutcome.verified,
        reason: '${report.failureReason} ${report.steps}',
      );
      final value = _preference('$work/host.sqlite');
      expect(value, startsWith('ask@r2@e2'), reason: value);
    } finally {
      await f.h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('离开与收紧在同一证据批：delete/retain 均 verified 且偏好不复活', () async {
    for (final disposition in [AiDisposition.delete, AiDisposition.retain]) {
      final f = await _EdgeFixture.create();
      try {
        await f.open();
        await f.write(Preference.allow, expectedRevision: 0);
        final id = 'o6-departure-${disposition.name}';
        final t0 = await f.snapshot(id);
        await f.write(Preference.disabled, expectedRevision: 1);
        await departAccount(f.h, accountId: _owner, disposition: disposition);
        await f.sync();

        final work = '${f.h.fixture.root.path}/restore-${disposition.name}';
        final report = await restoreSnapshot(f.h, t0, workDir: work);
        expect(
          report.outcome,
          RestoreOutcome.verified,
          reason:
              '${disposition.name}: ${report.failureReason} ${report.steps}',
        );
        expect(
          rawCount(
            '$work/host.sqlite',
            'ai_action_preferences',
            where: 'owner_id = ?',
            args: [_owner],
          ),
          0,
          reason: '${disposition.name} 后不得为已离开主人回插偏好行',
        );
        expect(
          rawCount(
            '$work/host.sqlite',
            'ai_profile',
            where: 'id = ?',
            args: [_profile],
          ),
          disposition == AiDisposition.retain ? 1 : 0,
        );
      } finally {
        await f.h.dispose();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
