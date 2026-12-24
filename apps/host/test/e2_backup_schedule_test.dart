/// R3/E2 每日快照调度：启动时已过计划时刻的补跑（真实 SQLite + 标记密文）。
@Timeout(Duration(minutes: 5))
library;

import 'package:jingyu_host/src/lifecycle/backup_snapshot_service.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

class _Stub extends HostModule {
  _Stub(this.name);
  @override
  final String name;
}

void main() {
  test('host boot past scheduleTime runs the daily snapshot once', () async {
    final fixture = await createBackupFixture(
      now: DateTime.utc(2026, 12, 4, 4, 0),
    );
    addTearDown(fixture.dispose);
    final snapshots = BackupSnapshotService(
      database: fixture.database,
      config: fixture.config(),
      clock: fixture.clock,
      encryptor: MarkerTestEncryptor(),
      verify: TestVerifyPort(),
      evidenceSync: TestEvidenceSync(fixture.database),
      volumeProbe: fixture.secondDiskProbe,
      stagingRoot: fixture.stagingRoot.path,
    );
    final registry = Registry();
    registry.register(_Stub('storage'));
    registry.register(_Stub('messages'));
    registry.register(
      LifecycleModule(
        clock: fixture.clock,
        backupSnapshots: snapshots,
      ),
    );
    await registry.boot();
    addTearDown(registry.shutdown);

    List<Map<String, Object?>> rows = const [];
    for (var i = 0; i < 200; i++) {
      rows = await fixture.database.query(
        'SELECT id, state FROM backup_snapshots',
      );
      if (rows.isNotEmpty && rows.single['state'] != 'created') break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(rows, hasLength(1));
    expect(rows.single['state'], 'verified');

    // 次日时间仍由调度器安排；此处只验证补跑与幂等（再次 runDaily 为 noop）。
    final second = await snapshots.runDaily();
    expect(second.noop, isTrue);
    final count = await fixture.database.query(
      'SELECT COUNT(*) AS c FROM backup_snapshots',
    );
    expect((count.single['c']! as num).toInt(), 1);
  });
}
