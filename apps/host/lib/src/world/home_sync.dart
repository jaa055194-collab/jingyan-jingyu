/// R3/W2 室内帧投影与订阅回执（world 模块内纯函数 + DTO）。
///
/// * 室内帧（`home: true`）按**同屏 ≤8** 收敛（NFR-04），且投影与观看者无关：
///   主人与有效室内访客在同一 `seq` 收到相同的居民集合/顺序与门状态，只是
///   `visits` 仍只含观看者自己的有效拜访（会话元数据，不是场景）。
/// * 排序（确定、视图无关）：本家空间居民（`residentId == spaceId`）→ 室内居民
///   （`location == indoor`）→ 其他；同级按 `updatedAt` 新者优先、`residentId`
///   字典序。溢出上限的居民不进入本帧（不伪造、不按观看者切换集合）。
/// * 单户同时访客 ≤4 由 presence 拜访受理拒绝第 5 位；本文件只负责帧投影，
///   不替代权限判定。
library;

import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'presence.dart';

/// 室内帧同屏居民上限（NFR-04）；与协议常量 [maxWorldHomeResidentsPerSnapshot] 一致。
const int maxHomeResidents = maxWorldHomeResidentsPerSnapshot;

/// 视图无关的室内帧居民投影：稳定排序后截断到 [limit]（默认 8）。
///
/// 输入必须是同一空间的可见居民（已过隐私门禁）；不修改入参、不读取观看者。
List<PresenceRecord> selectHomeResidents(
  List<PresenceRecord> visible, {
  required String spaceId,
  int limit = maxHomeResidents,
}) {
  final ranked = List<PresenceRecord>.of(visible);
  ranked.sort((a, b) {
    int rank(PresenceRecord record) {
      if (record.residentId == spaceId) return 0;
      if (record.location == VisitLocation.indoor) return 1;
      return 2;
    }

    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    final byTime = b.updatedAt.compareTo(a.updatedAt);
    if (byTime != 0) return byTime;
    return a.residentId.compareTo(b.residentId);
  });
  if (limit < 0) return const <PresenceRecord>[];
  return List<PresenceRecord>.unmodifiable(ranked.take(limit));
}

/// `enterHome` / `subscribeHome` 的订阅回执（HTTP JSON，R3/W2）。
///
/// * `seq`：本次初始全量快照的每空间单调序号；之后的事件/帧 `seq` 更大。
/// * `reset`：客户端游标不可续用（宿主重启换 epoch、游标超前等），必须以本次
///   全量快照重建场景。
/// * `replayed` / `gap`：游标之后重放的事件条数；`gap=true` 表示有更早事件已被
///   有界日志淘汰（快照仍权威，事件只是表现提示）。
/// * `frozen` / `frozenSince`：宿主当前离线冻结的标记与起始 UTC 毫秒。
final class HomeSubscriptionReceipt {
  const HomeSubscriptionReceipt({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    this.full = true,
    this.reset = false,
    this.replayed = 0,
    this.gap = false,
    this.frozen = false,
    this.frozenSince,
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final bool full;
  final bool reset;
  final int replayed;
  final bool gap;
  final bool frozen;
  final int? frozenSince;

  Map<String, Object?> toJson() => {
    'spaceId': spaceId,
    'epoch': epoch,
    'seq': seq,
    'tServer': tServer,
    'full': full,
    'reset': reset,
    'replayed': replayed,
    'gap': gap,
    'frozen': frozen,
    if (frozenSince != null) 'frozenSince': frozenSince,
  };
}
