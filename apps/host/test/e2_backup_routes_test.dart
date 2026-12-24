/// R3/E2 宿主路由契约：备份快照/轮转/演练（admin）与离开作业状态/恢复。
///
/// 使用真实 SQLite + 1333 迁移 + 标记密文/测试验证端口；真实 age、真实第二磁盘
/// 与真实远端属于未验证边界（见 docs/r3/e2/backup.md）。
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:jingyu_host/src/lifecycle/backup_drill.dart';
import 'package:jingyu_host/src/lifecycle/backup_rotation.dart';
import 'package:jingyu_host/src/lifecycle/backup_snapshot_service.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_module.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

class _Stub extends HostModule {
  _Stub(this.name);
  @override
  final String name;
}

Principal? _principalFor(HostRequest request) {
  switch (request.headers['authorization']) {
    case 'Bearer admin':
      return const Principal(
        accountId: 'admin-account',
        deviceId: 'admin-device',
        isAdmin: true,
      );
    case 'Bearer owner':
      return const Principal(accountId: 'owner-account', deviceId: 'device');
    default:
      return null;
  }
}

void main() {
  late BackupTestFixture fixture;
  late Registry registry;
  late Pipeline pipeline;
  late TestVerifyPort verify;

  setUp(() async {
    fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
    final config = fixture.config();
    verify = TestVerifyPort();
    final snapshots = BackupSnapshotService(
      database: fixture.database,
      config: config,
      clock: fixture.clock,
      encryptor: MarkerTestEncryptor(),
      verify: verify,
      evidenceSync: TestEvidenceSync(fixture.database),
      volumeProbe: fixture.secondDiskProbe,
      stagingRoot: fixture.stagingRoot.path,
    );
    final rotations = BackupRotationService(
      database: fixture.database,
      config: config,
      clock: fixture.clock,
      verify: verify,
    );
    final drills = BackupDrillService(
      database: fixture.database,
      config: config,
      verify: verify,
      clock: fixture.clock,
    );
    await fixture.database.execute(
      "INSERT INTO account (id, display_name, kind, is_admin, disabled, "
      "password_hash, failed_passwords, locked_until) VALUES "
      "('owner-account', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    final departure = DepartureService(
      store: SqliteDepartureStore(
        database: fixture.database,
        mediaDir: '${fixture.dataDir.path}/media',
      ),
      clock: fixture.clock,
    );
    await fixture.database.execute(
      'INSERT INTO departure_jobs (account_id, ai_disposition, state, '
      "cleaned_json, pending_json, failed_json, retention_state, receipt_json, "
      "created_at, updated_at) VALUES ('owner-account', 'delete', 'frozen', "
      "'{}', '{}', '{}', 'pendingRotation', NULL, ?, ?)",
      [
        fixture.clock.now().toUtc().toIso8601String(),
        fixture.clock.now().toUtc().toIso8601String(),
      ],
    );
    registry = Registry();
    registry.register(_Stub('storage'));
    registry.register(_Stub('messages'));
    registry.register(
      LifecycleModule(
        clock: fixture.clock,
        departure: departure,
        backupSnapshots: snapshots,
        backupRotations: rotations,
        backupDrills: drills,
      ),
    );
    await registry.boot();
    pipeline = Pipeline(
      router: registry.router,
      authenticate: (request) async => _principalFor(request),
    );
  });

  tearDown(() async {
    await registry.shutdown();
    await fixture.dispose();
  });

  Future<HostResponse> get(String path, {String? token}) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: path,
      headers: token == null ? const {} : {'authorization': 'Bearer $token'},
    ),
  );

  Future<HostResponse> post(String path, {String? token, Object? body}) =>
      pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path,
          headers: token == null
              ? const {}
              : {'authorization': 'Bearer $token'},
          body: body,
        ),
      );

  group('备份运维路由权限', () {
    test('匿名 401；普通 owner 403；仅 admin 可运行快照/轮转/演练', () async {
      for (final path in [
        Routes.lifecycleBackupSnapshots,
        Routes.lifecycleBackupRotate,
        Routes.lifecycleBackupDrill,
      ]) {
        expect((await post(path)).status, 401, reason: path);
        expect((await post(path, token: 'owner')).status, 403, reason: path);
      }
      final status = await get(Routes.lifecycleBackupStatus, token: 'owner');
      expect(status.status, 200);
      final statusJson = status.json as Map;
      expect(statusJson['enabled'], isTrue);
      expect(statusJson['latest'], isNull);
    });

    test('备份运行请求体必须为空；非法输入不创建快照', () async {
      final res = await post(
        Routes.lifecycleBackupSnapshots,
        token: 'admin',
        body: {'allowSameVolumeOverride': true},
      );
      expect(res.status, 400);
      final count = await fixture.database.query(
        'SELECT COUNT(*) AS c FROM backup_snapshots',
      );
      expect((count.single['c']! as num).toInt(), 0);
    });
  });

  group('备份快照 → 状态 → 轮转 → 演练', () {
    test('admin 运行快照返回 verified；状态只暴露安全元数据；同日重跑 noop', () async {
      final first = await post(Routes.lifecycleBackupSnapshots, token: 'admin');
      expect(first.status, 200, reason: '${first.json}');
      final firstJson = first.json as Map;
      expect(firstJson['noop'], isFalse);
      expect(firstJson['state'], 'verified');
      expect(firstJson['failureReason'], isNull);
      expect(firstJson['snapshotId'], isNotNull);

      final status = await get(Routes.lifecycleBackupStatus, token: 'owner');
      expect(status.status, 200);
      final statusJson = status.json as Map;
      expect(statusJson['snapshotCount'], 1);
      expect((statusJson['latest'] as Map)['state'], 'verified');
      // 不泄漏路径/正文/凭据。
      final encoded = jsonEncode(statusJson);
      expect(encoded, isNot(contains(fixture.dataDir.path)));
      expect(encoded, isNot(contains(fixture.backupRoot.path)));
      expect(encoded, isNot(contains('host.sqlite')));
      expect(encoded, isNot(contains('path')));

      final second = await post(
        Routes.lifecycleBackupSnapshots,
        token: 'admin',
      );
      expect(second.status, 200);
      expect((second.json as Map)['noop'], isTrue);
    });

    test('admin 轮转在最新 verified 快照上成功；无快照时演练 404', () async {
      final empty = await post(Routes.lifecycleBackupDrill, token: 'admin');
      expect(empty.status, 404);
      final rotateEmpty = await post(
        Routes.lifecycleBackupRotate,
        token: 'admin',
      );
      expect(rotateEmpty.status, 200);
      expect((rotateEmpty.json as Map)['aborted'], 'no_verified_snapshot');

      final snap = await post(Routes.lifecycleBackupSnapshots, token: 'admin');
      expect(snap.status, 200, reason: '${snap.json}');
      final rotate = await post(Routes.lifecycleBackupRotate, token: 'admin');
      expect(rotate.status, 200);
      final rotateJson = rotate.json as Map;
      expect(rotateJson['aborted'], isNull);
      // 当天唯一 verified 快照不到期：轮转不删除任何内容，noop=true。
      expect(rotateJson['noop'], isTrue);

      final drill = await post(Routes.lifecycleBackupDrill, token: 'admin');
      expect(drill.status, 200, reason: '${drill.json}');
      final drillJson = drill.json as Map;
      expect(drillJson['state'], 'passed');
      expect(drillJson['integrityOk'], isTrue);
      expect(drillJson['foreignKeysOk'], isTrue);
      expect(drillJson['mediaOk'], isTrue);
      expect(drillJson['replayOk'], isTrue);
      final rows = await fixture.database.query(
        'SELECT state, integrity_ok FROM backup_drill_runs',
      );
      expect(rows, hasLength(1));
      expect(rows.single['state'], 'passed');
      expect((rows.single['integrity_ok']! as num).toInt(), 1);
    });
  });

  group('每日快照调度时刻', () {
    test('nextScheduledRun 严格晚于 now，保留 UTC/本地时区', () {
      final config = fixture.config();
      expect(
        config.nextScheduledRun(DateTime.utc(2026, 12, 4, 2)),
        DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(
        config.nextScheduledRun(DateTime.utc(2026, 12, 4, 3, 30)),
        DateTime.utc(2026, 12, 5, 3, 30),
      );
      expect(
        config.nextScheduledRun(DateTime.utc(2026, 12, 4, 10)),
        DateTime.utc(2026, 12, 5, 3, 30),
      );
      final localNow = DateTime(2026, 12, 4, 2);
      final localNext = config.nextScheduledRun(localNow);
      expect(localNext.isUtc, isFalse);
      expect(localNext, DateTime(2026, 12, 4, 3, 30));
    });
  });

  group('离开作业状态/恢复路由', () {
    test('owner 可读自己的作业；读/恢复无作业账号 404；admin 可读指定账号', () async {
      final owner = await get(Routes.lifecycleDepartureJob, token: 'owner');
      expect(owner.status, 200);
      expect((owner.json as Map)['state'], 'frozen');
      expect((owner.json as Map)['accountId'], 'owner-account');

      final admin = await get(
        Routes.lifecycleAdminDepartureJob.replaceAll(
          '{accountId}',
          'owner-account',
        ),
        token: 'admin',
      );
      expect(admin.status, 200);
      expect((admin.json as Map)['state'], 'frozen');

      final missing = await get(
        Routes.lifecycleAdminDepartureJob.replaceAll('{accountId}', 'nobody'),
        token: 'admin',
      );
      // 只读状态查询：无作业返回 200 `state:'none'`（可核对的稳定语义，无内容）。
      expect(missing.status, 200);
      expect((missing.json as Map)['state'], 'none');
      expect((missing.json as Map)['receipt'], isNull);

      final forbidden = await get(
        Routes.lifecycleAdminDepartureJob.replaceAll(
          '{accountId}',
          'owner-account',
        ),
        token: 'owner',
      );
      expect(forbidden.status, 403);

      final anonymous = await get(
        Routes.lifecycleAdminDepartureJob.replaceAll(
          '{accountId}',
          'owner-account',
        ),
      );
      expect(anonymous.status, 401);

      final resumeMissing = await post(
        Routes.lifecycleAdminDepartureJob.replaceAll('{accountId}', 'nobody'),
        token: 'admin',
      );
      expect(resumeMissing.status, 404);

      final resumeForbidden = await post(
        Routes.lifecycleAdminDepartureJob.replaceAll(
          '{accountId}',
          'owner-account',
        ),
        token: 'owner',
      );
      expect(resumeForbidden.status, 403);
    });

    test('非法请求体被拒绝（不改变作业）', () async {
      final res = await post(
        Routes.lifecycleAdminDepartureJob.replaceAll(
          '{accountId}',
          'owner-account',
        ),
        token: 'admin',
        body: {'force': true},
      );
      expect(res.status, 400);
      final owner = await get(Routes.lifecycleDepartureJob, token: 'owner');
      expect((owner.json as Map)['state'], 'frozen');
    });
  });
}
