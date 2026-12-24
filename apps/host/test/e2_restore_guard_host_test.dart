/// R3/E2 恢复目录守卫的宿主启动集成（F22）。
///
/// 未验证恢复目录启动时：不打开/迁移/创建任何数据库文件，不装配调度/代理/投递
/// 模块，只提供公开只读状态路由并报告 pending_verification。
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/lifecycle/restore_data_dir_guard.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-e2-guard-host-');
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> writeState({
    required bool verified,
    String outcome = 'running',
  }) async {
    await File('${dir.path}/$restoreStateFileName').writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'jobId': 'restore-1',
        'snapshotId': 'snap-1',
        'archiveSha256': 'a' * 64,
        'verified': verified,
        'evidenceSeq': 3,
        'evidenceHeadSeq': 5,
        'outcome': outcome,
        'updatedAt': '2026-12-24T03:00:00.000000Z',
      }),
    );
  }

  test(
    'pending restored dir: no DB opened/created, only read-only status route',
    () async {
      await writeState(verified: false, outcome: 'pending_verification');
      final host = await buildHost(
        config: HostConfig(dataDir: dir.path),
        clock: FakeClock(DateTime.utc(2026, 12, 24, 4)),
      );
      addTearDown(host.shutdown);

      // 未打开/创建 host.sqlite，也未创建 WAL/SHM；无任何写模块启动。
      expect(File('${dir.path}/host.sqlite').existsSync(), isFalse);
      expect(File('${dir.path}/host.sqlite-wal').existsSync(), isFalse);
      expect(File('${dir.path}/host.sqlite-shm').existsSync(), isFalse);

      final status = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.lifecycleRestoreStatus),
      );
      expect(status.status, 200);
      final json = status.json as Map;
      expect(json['mode'], 'pendingVerification');
      expect(json['restored'], isTrue);
      expect(json['verified'], isFalse);
      expect(json['writable'], isFalse);
      expect(json['pendingVerification'], isTrue);
      expect(json['reason'], 'pending_verification');
      expect(json['writesEnabled'], isFalse);
      expect(json['restoreOnly'], isTrue);
      // 不泄漏任何路径/内容。
      final raw = jsonEncode(json);
      expect(raw, isNot(contains(dir.path)));
      expect(raw, isNot(contains('host.sqlite')));

      // 写路由根本不存在（不是 401/403 后仍可能可用），也不存在任何调度模块。
      for (final path in [
        Routes.lifecycleBackupSnapshots,
        Routes.lifecycleBackupRotate,
        Routes.lifecycleDepartureReceipt,
        Routes.lifecycleDepartureJob,
      ]) {
        final res = await host.pipeline.handle(
          HostRequest(method: 'POST', path: path, body: const {}),
        );
        expect(res.status, 404, reason: path);
      }
      expect(File('${dir.path}/host.sqlite').existsSync(), isFalse);
    },
  );

  test(
    'state marker without verified marker stays read-only with verified_marker_missing',
    () async {
      await writeState(verified: false, outcome: 'verified');
      final host = await buildHost(
        config: HostConfig(dataDir: dir.path),
        clock: FakeClock(DateTime.utc(2026, 12, 24, 4)),
      );
      addTearDown(host.shutdown);
      final status = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.lifecycleRestoreStatus),
      );
      expect(status.status, 200);
      final json = status.json as Map;
      expect(json['writable'], isFalse);
      // 状态标记自称 verified 但 verified.json 缺失 → 仍拒绝写入。
      expect(json['reason'], 'verified_marker_missing');
      expect(File('${dir.path}/host.sqlite').existsSync(), isFalse);
    },
  );
}
