/// 有机体 O6：E1 导出域声明与 E2 离开清理/删除水位处置规则验收。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/export_capabilities.dart';
import 'package:jingyu_host/src/lifecycle/export_package.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:test/test.dart';

import 'organism_o6_support.dart';

void main() {
  test('v2 能力表与预检显式声明动作偏好/实例头不支持迁移，并说明重新授权要求', () async {
    final cap = exportDomainCapabilityV2('organismActionPreferences');
    expect(cap, isNotNull);
    expect(cap!.exportSupported, isFalse);
    expect(cap.importSupported, isFalse);
    expect(cap.boundary, contains('重新'));
    expect(cap.boundary, contains('ask'));

    final stateCap = exportDomainCapabilityV2('organismInstanceState');
    expect(stateCap, isNotNull);
    expect(stateCap!.exportSupported, isFalse);
    expect(stateCap.importSupported, isFalse);

    // v2 预检：这两个域出现在 domains（state=unsupported）与 unsupportedDomains。
    final service = ExportPackageService(
      source: _EmptySource(),
      clock: FakeClock(DateTime.utc(2026, 12, 27, 6)),
      store: InMemoryExportPackageStore(),
    );
    final pre = await service.preflight('owner-a');
    expect(pre.isOk, isTrue);
    final plan = pre.value;
    final byId = <String, Map<String, Object?>>{
      for (final d in plan['domains']! as List)
        (d as Map)['id']! as String: d.cast<String, Object?>(),
    };
    expect(byId['organismActionPreferences']!['state'], 'unsupported');
    expect(byId['organismActionPreferences']!['importSupported'], isFalse);
    expect(byId['organismInstanceState']!['state'], 'unsupported');
    final unsupported = [
      for (final u in plan['unsupportedDomains']! as List)
        (u as Map)['id'] as String,
    ];
    expect(
      unsupported,
      containsAll(['organismActionPreferences', 'organismInstanceState']),
    );
  });

  test('离开清理（delete 处置）：O6 三张表均清空且同事务留下 O6 删除水位，不阻塞离开', () async {
    final h = await O6Harness.open();
    try {
      await h.seedDefaultInstance();
      await h.seedSecondInstance();
      final epochA = await h.openGrant(expectedRevision: 0);
      await h.openGrant(
        owner: o6OwnerB,
        profile: o6ProfileB,
        expectedRevision: 0,
      );

      for (final (owner, profile) in [
        (o6Owner, o6Profile),
        (o6OwnerB, o6ProfileB),
      ]) {
        await h.instances.initializeInstance(
          ownerId: owner,
          aiProfileId: profile,
          requestId: 'init-$owner',
        );
        await h.preferences.write(
          ownerId: owner,
          aiProfileId: profile,
          actionId: 'voice.read',
          scopeId: 'owner_private',
          preference: Preference.disabled,
          expectedRevision: 0,
          expectedAuthEpoch: owner == o6Owner
              ? epochA
              : (await h.heads.authorization(
                  ownerId: owner,
                  aiProfileId: profile,
                )).authEpoch,
        );
      }
      expect(await h.tableCount('ai_state_heads'), 2);
      expect(await h.tableCount('ai_action_preferences'), 2);

      final store = SqliteDepartureStore(
        database: h.db,
        mediaDir: '${h.dir.path}/media',
      );
      await store.purge(o6Owner, aiDisposition: AiDisposition.delete);

      // O6 三张表中已离开账号的行全部清理（含回执表与动作偏好表），其他账号保留。
      for (final table in [
        'ai_state_heads',
        'ai_instance_init_receipts',
        'ai_action_preferences',
      ]) {
        final rows = await h.db.query(
          'SELECT COUNT(*) AS c FROM $table WHERE owner_id = ?',
          [o6Owner],
        );
        expect(rows.single['c'], 0, reason: '$table 不得残留离开者数据');
      }
      expect(await h.tableCount('ai_state_heads'), 1, reason: '他人实例数据不受影响');
      expect(await h.tableCount('ai_action_preferences'), 1);

      // 同事务写下的 O6 删除水位（防复活凭证）。
      final wm = await h.db.query(
        "SELECT scope_key, sequence FROM owner_delete_watermarks WHERE owner_id = ? AND scope_key LIKE 'organism:%'",
        [o6Owner],
      );
      final scopes = wm.map((r) => r['scope_key'] as String).toSet();
      expect(
        scopes,
        containsAll([
          'organism:state',
          'organism:preferences',
          'organism:state:$o6Profile',
        ]),
      );
      for (final row in wm) {
        expect((row['sequence']! as int), greaterThan(0));
      }
    } finally {
      await h.dispose();
    }
  });
}

class _EmptySource implements ExportSource {
  @override
  Future<Map<String, Object?>?> persona(String ownerAccountId) async => null;

  @override
  Future<List<ExportConversation>> conversations(String ownerAccountId) async =>
      const [];

  @override
  Future<List<Map<String, Object?>>> memories(String ownerAccountId) async =>
      const [];

  @override
  Future<List<Map<String, Object?>>> attachments(String ownerAccountId) async =>
      const [];
}
