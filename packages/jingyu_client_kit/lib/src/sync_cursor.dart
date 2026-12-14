/// 差集同步游标（FR-14、AC-18）。
///
/// 客户端为每个会话记住 `last_ack`；收到消息时按 seq 合并，
/// 发现缺口（收到 seq=5 但本地只到 3）就请求差集补齐，不盲目追加。
library;

/// 一次合并的结论。
enum MergeOutcome {
  /// 正好是下一条，已前进。
  applied,

  /// 已见过（重复下发或重连重放），忽略。
  duplicate,

  /// 有缺口，需要从 [SyncCursor.lastSeq] 之后拉差集。
  gap,
}

/// 单会话游标。
class SyncCursor {
  SyncCursor({this.lastSeq = 0});

  /// 本地已收到、或由宿主明确声明已扫描过滤的最大 seq。
  int lastSeq;

  /// 合并一条服务端消息的 seq。
  ///
  /// [scannedThroughSeq] 仅在宿主明确报告该游标时使用：闪照等按查看者过滤的
  /// 隐藏行会留下真实序号空洞，允许游标越过该空洞；无游标仍严格连续。
  ///
  /// 越过已证明的缺口时只把游标推进到**当前消息**，不直接跳到扫描上界：页尾
  /// 上界由整页提交（`ClientShellController.applySyncPage`）在所有可见行落盘
  /// 后统一提交，否则同页后续可见行会被误判为重复而丢弃。
  MergeOutcome accept(int seq, {int? scannedThroughSeq}) {
    if (seq <= lastSeq) return MergeOutcome.duplicate;
    if (seq == lastSeq + 1) {
      lastSeq = seq;
      return MergeOutcome.applied;
    }
    if (scannedThroughSeq != null && scannedThroughSeq >= seq) {
      lastSeq = seq;
      return MergeOutcome.applied;
    }
    return MergeOutcome.gap;
  }

  /// 越过宿主明确声明"已删除"的序号（P1-01）。
  ///
  /// 账号离开保留群后消息被真实删除，seq 不再分配；这类空洞没有消息行可合并，
  /// 只能按宿主的删除记录前进。默认只接受紧邻的下一条（[allowGaps] 为 false），
  /// 与宿主的严格缺口判定一致；当同一页还带有过滤器扫描游标（闪照隐藏行）时，
  /// 删除序号可能与隐藏序号交错，此时允许跨过那些既非删除也非可见的序号。
  /// 已经越过的返回 false，让调用方按重复下发处理。
  bool skip(int seq, {bool allowGaps = false}) {
    if (seq <= lastSeq) return false;
    if (seq != lastSeq + 1 && !allowGaps) return false;
    lastSeq = seq;
    return true;
  }

  /// 合并一页差集（必须按 seq 升序）。返回实际前进到的 seq。
  ///
  /// 页内出现缺口时停在缺口前，调用方应继续拉取。
  int acceptPage(Iterable<int> seqs) {
    for (final seq in seqs) {
      if (accept(seq) == MergeOutcome.gap) break;
    }
    return lastSeq;
  }
}
