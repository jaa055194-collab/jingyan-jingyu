/// 串行连接观测：一次公开 Database 调用的排队与执行耗时。
///
/// 观测是可选项：不注册 [DatabaseObserver] 时连接保持原有行为，也不产生
/// 任何事件。事件在操作完成时同步回调，回调内不得再访问数据库（事务内
/// 调用外层 Database 仍会被 Zone 守卫拒绝），也不得抛出异常；实现不得做
/// 任何 I/O，只应把样本累加到内存统计里。
library;

/// 一次已提交的公开 `query`/`execute`/`transaction` 调用的观测值。
///
/// 事务内部的 Tx 操作不产生事件；被 Zone 守卫或关闭状态直接拒绝的调用
/// 没有提交到串行队列，同样不产生事件。
class DatabaseOpEvent {
  const DatabaseOpEvent({
    required this.op,
    required this.queueWait,
    required this.duration,
    required this.busy,
  });

  /// 操作种类：`'query'`、`'execute'` 或 `'transaction'`。
  final String op;

  /// 从提交到真正拿到串行连接开始执行的排队等待。
  final Duration queueWait;

  /// 拿到连接后方法体的执行耗时（事务含提交或回滚）。
  final Duration duration;

  /// 方法体是否因 SQLITE_BUSY（resultCode 5 / database is locked）失败。
  final bool busy;
}

/// 同步观测回调。必须不抛异常、不做 I/O；抛出的异常会被连接吞掉，
/// 不影响数据库操作本身的结果。
typedef DatabaseObserver = void Function(DatabaseOpEvent event);
