/// R3/W3 生产装配验证（评审修复 4）：`defaultModules`/`composeConversation` 必须把
/// 同一个 SqliteSpaceLayoutStore 注入 `WorldJourneyService` 与 `WorldModule`，
/// 并把同一 DoorRegistry 共享给 journeys / walk / sync，否则生产环境
/// `startRoomMove` 恒为 layout store unavailable，门感知 A* 不可达。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/world/default_layout.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:test/test.dart';

void main() {
  test(
    '生产装配：journeys 与 WorldModule 共享同一布局存储；门仓库共享给 journeys/walk；roomMove 门感知可达',
    () async {
      final dir = await Directory.systemTemp.createTemp('world-w3-composition-');
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      Host? host;
      try {
        host = await buildHost(
          config: HostConfig(dataDir: dir.path),
          clock: clock,
        );
        final services = host.registry.services;
        final presence = services.get<PresenceService>();
        final layouts = services.get<SpaceLayoutStore>();
        final journeys = services.get<WorldJourneyService>();
        final doors = services.get<DoorRegistry>();
        final walks = services.get<WalkAuthorityService>();

        // R3/W5：journeys 使用 DefaultingSpaceLayoutStore 包装（无保存行 → 默认 400㎡）；
    // 包装的 inner 与注册的 SQLite 布局存储仍是同一共享实例。
    // 同一共享实例：WorldModule 注册的布局存储/门仓库就是注入 journeys 与
        // walk 权威的那一份（生产组合根只 new 一次）。
        expect(journeys.layoutStore, isNotNull);
        expect(
          (journeys.layoutStore as DefaultingSpaceLayoutStore).inner,
          same(layouts),
        );
        expect(journeys.doors, same(doors));
        expect(walks.doors, same(doors));

        // 通过宿主注册的共享布局存储保存 canonical manifest 布局。
        final manifest = InteriorManifest.canonical;
        final saved = await layouts.save(
          spaceId: 'owner',
          expectedVersion: 0,
          style: RoomStyle.modern,
          rooms: [
            for (final id in manifest.roomIds)
              RoomLayout(roomId: id, name: id, furniture: const []),
          ],
          format: SpaceLayoutFormat.manifest,
          manifestVersion: manifest.version,
          manifestSha256: manifest.sha256Hex,
        );
        expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
        final reg = await presence.registerResident(
          residentId: 'ai',
          homeSpaceId: 'owner',
        );
        expect(reg.isOk, isTrue);

        // 全部门关闭：master 不可达 → Ok(null)（不是 unavailable/布局缺失）。
        final blocked = await journeys.startRoomMove(
          residentId: 'ai',
          homeSpaceId: 'owner',
          activity: 'sleeping', // → master，需铰链门 master
        );
        expect(
          blocked.isOk,
          isTrue,
          reason: blocked.failureOrNull?.message,
        );
        expect(blocked.value, isNull);
        expect(journeys.hasActive('ai'), isFalse);

        // 打开 master 门后门感知 A* 成行，并真正到达 master（生产装配可达）。
        await doors.set(spaceId: 'owner', doorId: 'master', open: true);
        final started = await journeys.startRoomMove(
          residentId: 'ai',
          homeSpaceId: 'owner',
          activity: 'sleeping',
        );
        expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
        expect(started.value, isNotNull);
        for (var i = 0; i < 40 && journeys.hasActive('ai'); i++) {
          clock.advance(const Duration(milliseconds: 250));
          await journeys.tick();
        }
        expect(journeys.current('ai')!.status, JourneyStatus.completed);
        expect((await presence.record('ai')).value.cellId, 'master');
      } finally {
        await host?.shutdown();
        try {
          await dir.delete(recursive: true);
        } catch (_) {
          // Windows 上偶发文件占用；临时目录由系统清理。
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
