/// 有机体 O6：动作偏好双版本 CAS、安全默认、撤权/改绑/切号失效测试。
library;

import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/src/ai/organism/organism_action_preference_store.dart';
import 'package:test/test.dart';

import 'organism_o6_support.dart';

void main() {
  late O6Harness h;

  setUp(() async {
    h = await O6Harness.open();
    await h.seedDefaultInstance();
    await h.seedSecondInstance();
    await h.openGrant(expectedRevision: 0);
    await h.instances.initializeInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      requestId: 'init-1',
    );
  });

  tearDown(() async {
    await h.dispose();
  });

  Future<int> currentRevision(
    String owner,
    String profile,
    String actionId,
    String scopeId,
  ) async {
    final rows = await h.db.query(
      'SELECT revision FROM ai_action_preferences WHERE owner_id = ? '
      'AND ai_profile_id = ? AND action_id = ? AND scope_id = ?',
      [owner, profile, actionId, scopeId],
    );
    if (rows.isEmpty) return 0;
    return (rows.single['revision']! as num).toInt();
  }

  Future<OrganismActionPreferenceRow> writeVoiceRead(
    Preference value, {
    int? expectedRevision,
    int? expectedAuthEpoch,
    String owner = o6Owner,
    String profile = o6Profile,
    String actionId = 'voice.read',
    String scopeId = 'owner_private',
  }) async {
    final epoch =
        expectedAuthEpoch ??
        (await h.heads.authorization(
          ownerId: owner,
          aiProfileId: profile,
        )).authEpoch;
    final revision =
        expectedRevision ??
        await currentRevision(owner, profile, actionId, scopeId);
    final result = await h.preferences.write(
      ownerId: owner,
      aiProfileId: profile,
      actionId: actionId,
      scopeId: scopeId,
      preference: value,
      expectedRevision: revision,
      expectedAuthEpoch: epoch,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<OrganismActionPreferenceView> readVoiceRead({
    String owner = o6Owner,
    String profile = o6Profile,
    String actionId = 'voice.read',
    String scopeId = 'owner_private',
  }) async {
    final view = await h.preferences.read(
      ownerId: owner,
      aiProfileId: profile,
      actionId: actionId,
      scopeId: scopeId,
    );
    expect(view.isOk, isTrue, reason: '${view.failureOrNull}');
    return view.value;
  }

  test('未设置过的动作偏好按安全默认（ask 需确认），不默认放行', () async {
    final view = await readVoiceRead();
    expect(view.availability, Availability.confirmationRequired);
    expect(view.preference, Preference.ask);
    expect(view.reason, 'approval_required');
    expect(view.isDefault, isTrue);
    expect(view.revision, 0);
    expect(view.authEpoch, 0);
  });

  test('写入后按行返回；CAS 双版本冲突返回最新值', () async {
    final epoch = (await h.heads.authorization(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    )).authEpoch;
    final row = await writeVoiceRead(Preference.allow);
    expect(row.revision, 1);
    expect(row.authEpoch, epoch);

    final view = await readVoiceRead();
    expect(view.availability, Availability.available);
    expect(view.preference, Preference.allow);
    expect(view.isDefault, isFalse);

    final staleRevision = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.disabled,
      expectedRevision: 0,
      expectedAuthEpoch: epoch,
    );
    expect(staleRevision.failureOrNull?.code.name, 'conflict');
    expect(staleRevision.failureOrNull?.details['latestRevision'], 1);

    final staleEpoch = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.disabled,
      expectedRevision: 1,
      expectedAuthEpoch: epoch + 99,
    );
    expect(staleEpoch.failureOrNull?.code.name, 'conflict');
    expect(staleEpoch.failureOrNull?.details['currentAuthEpoch'], epoch);

    // 非本人、未知动作与非法 key 都被拒绝。
    final cross = await h.preferences.write(
      ownerId: o6OwnerB,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 0,
      expectedAuthEpoch: epoch,
    );
    expect(cross.failureOrNull?.code.name, 'notFound');
    final unknown = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'unknown.action',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 0,
      expectedAuthEpoch: epoch,
    );
    expect(unknown.failureOrNull?.code.name, 'invalidArgument');
  });

  test('同值幂等写不递增修订；收紧留证，放宽不留证', () async {
    await writeVoiceRead(Preference.allow);
    expect(await h.tableCount('ai_action_preferences'), 1);
    final beforeEvidence = await h.evidenceCountFor('organism_action_revoked');
    await writeVoiceRead(Preference.allow);
    expect(
      await currentRevision(o6Owner, o6Profile, 'voice.read', 'owner_private'),
      1,
    );
    expect(await h.evidenceCountFor('organism_action_revoked'), beforeEvidence);

    // 严格度序为 allow(0) < ask(1) < disabled(2)：只有变严才留证。
    await writeVoiceRead(Preference.ask);
    expect(
      await currentRevision(o6Owner, o6Profile, 'voice.read', 'owner_private'),
      2,
    );
    expect(
      await h.evidenceCountFor('organism_action_revoked'),
      beforeEvidence + 1,
    );
    expect(
      (await readVoiceRead()).availability,
      Availability.confirmationRequired,
    );

    await writeVoiceRead(Preference.disabled);
    expect(
      await currentRevision(o6Owner, o6Profile, 'voice.read', 'owner_private'),
      3,
    );
    expect(
      await h.evidenceCountFor('organism_action_revoked'),
      beforeEvidence + 2,
    );
    expect((await readVoiceRead()).availability, Availability.ownerDisabled);
    expect((await readVoiceRead()).reason, 'owner_disabled');

    // 放宽（disabled→ask、ask→allow）都不再产生收紧证据。
    await writeVoiceRead(Preference.ask);
    await writeVoiceRead(Preference.allow);
    expect(
      await h.evidenceCountFor('organism_action_revoked'),
      beforeEvidence + 2,
    );
  });

  test('A→B→A（授权→撤权→重开）：旧代次请求失效，旧 allow 不继承', () async {
    final epochA = await h.openGrant(expectedRevision: 1);
    await writeVoiceRead(Preference.allow, expectedAuthEpoch: epochA);
    final before = await readVoiceRead();
    expect(before.preference, Preference.allow);

    await h.revokeGrant(expectedRevision: epochA);
    final revokedView = await readVoiceRead();
    expect(revokedView.availability, Availability.unavailable);
    expect(revokedView.reason, 'grant_required');

    final writeWhileRevoked = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 1,
      expectedAuthEpoch: epochA,
    );
    expect(writeWhileRevoked.failureOrNull?.code.name, 'notFound');

    // 再次授权（新 epoch）：旧 allow 必须失效，回安全默认 ask，不能复活。
    final epochB = await h.openGrant(expectedRevision: epochA + 1);
    expect(epochB, greaterThan(epochA));
    final viewAfterReopen = await readVoiceRead();
    expect(viewAfterReopen.availability, Availability.confirmationRequired);
    expect(viewAfterReopen.preference, Preference.ask);
    expect(viewAfterReopen.reason, 'auth_epoch_mismatch');
    expect(viewAfterReopen.isDefault, isTrue);

    // 用旧 epoch 写入仍被拒绝；旧行保留但不生效（撤权保留，未物理删除）。
    final oldEpochWrite = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 1,
      expectedAuthEpoch: epochA,
    );
    expect(oldEpochWrite.failureOrNull?.code.name, 'conflict');
    expect(await h.tableCount('ai_action_preferences'), 1);

    // 新 epoch + 最新偏好修订 → 写入生效（显式重新设置，不自动沿用旧授权）。
    await writeVoiceRead(Preference.allow, expectedAuthEpoch: epochB);
    final latest = await readVoiceRead();
    expect(latest.availability, Availability.available);
    expect(latest.reason, 'ready');
    expect(latest.authEpoch, epochB);
  });

  test('改绑后重新绑定：旧授权/旧请求失效且产生撤权证据', () async {
    final epoch = await h.openGrant(expectedRevision: 1);
    await writeVoiceRead(Preference.allow, expectedAuthEpoch: epoch);
    final evidenceBefore = await h.evidenceCountFor('organism_grant_revoked');

    // 307/505 触发器：ai_operator 归属变化使 grant 失效并推进代次。
    await h.db.execute(
      'UPDATE ai_operator SET operator_id = ? WHERE ai_id = ?',
      [o6OwnerB, o6Ai],
    );
    expect(
      await h.evidenceCountFor('organism_grant_revoked'),
      greaterThan(evidenceBefore),
      reason: '既有触发器导致的授权失效也必须留下 O6 撤权证据',
    );
    // 改绑后实例不再属于原 owner：按 404 防探测拒绝，不回带状态。
    final afterTransfer = await h.preferences.read(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
    );
    expect(afterTransfer.failureOrNull?.code.name, 'notFound');

    // 改绑回来：旧请求不能复活。
    await h.db.execute(
      'UPDATE ai_operator SET operator_id = ? WHERE ai_id = ?',
      [o6Owner, o6Ai],
    );
    final staleEpochWrite = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 1,
      expectedAuthEpoch: epoch,
    );
    expect(staleEpochWrite.failureOrNull?.code.name, 'notFound');
  });

  test('切号再切回：跨实例行互不泄漏；回到原主也需要新代次重新设置', () async {
    await h.openGrant(
      owner: o6OwnerB,
      profile: o6ProfileB,
      expectedRevision: 0,
    );
    await writeVoiceRead(Preference.allow);
    // 另一 owner 的实例写入与读取都不受影响。
    await writeVoiceRead(
      Preference.disabled,
      owner: o6OwnerB,
      profile: o6ProfileB,
    );
    expect((await readVoiceRead()).preference, Preference.allow);
    expect(
      (await readVoiceRead(owner: o6OwnerB, profile: o6ProfileB)).preference,
      Preference.disabled,
    );

    final otherRows = await h.preferences.listForInstance(
      ownerId: o6OwnerB,
      aiProfileId: o6Profile,
    );
    expect(otherRows.failureOrNull?.code.name, 'notFound');

    final own = await h.preferences.listForInstance(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
    );
    expect(own.isOk, isTrue);
    expect(own.value, hasLength(1));
    expect(own.value.single.actionId, 'voice.read');
  });

  test('升级回滚后：旧 allow 只读需确认，disabled 撤权保留，写入被拒绝', () async {
    await writeVoiceRead(Preference.allow);
    await writeVoiceRead(
      Preference.disabled,
      actionId: 'world.sit',
      scopeId: 'seat-1',
    );
    await h.upgrade.runAndCutover();
    final rolledBack = await h.upgrade.rollback();
    expect(rolledBack!.status.name, 'rolledBack');
    expect(rolledBack.readVersion, 1);
    expect(rolledBack.writerEnabled, isFalse);

    final voice = await readVoiceRead();
    expect(voice.readOnly, isTrue);
    expect(voice.availability, Availability.confirmationRequired);
    expect(voice.reason, 'upgrade_read_only');

    final seat = await readVoiceRead(actionId: 'world.sit', scopeId: 'seat-1');
    expect(seat.availability, Availability.ownerDisabled, reason: '回退也必须保留撤权');

    final head = await h.heads.read(ownerId: o6Owner, aiProfileId: o6Profile);
    expect(head, isNotNull, reason: '回退后实例头仍可读');

    final blocked = await h.preferences.write(
      ownerId: o6Owner,
      aiProfileId: o6Profile,
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 1,
      expectedAuthEpoch: (await h.heads.authorization(
        ownerId: o6Owner,
        aiProfileId: o6Profile,
      )).authEpoch,
    );
    expect(blocked.failureOrNull?.code.name, 'conflict');

    // 已回滚的升级不会因再次启动自动覆盖运维回滚决定。
    final again = await h.upgrade.runAndCutover();
    expect(again.reason, 'rolled_back');
    expect(again.state!.writerEnabled, isFalse);
  });
}
