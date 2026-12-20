/// world 推送的传输侧契约（中立层，避免 stream 模块依赖 world 模块）。
///
/// 架构约束：`tool/architecture/check_imports.py` 禁止 `src/` 下新增跨模块 import。
/// stream（传输层）需要投递 world 帧并接收连接关闭回调，world 模块需要把自己的
/// 同步服务接到传输层——两侧都只依赖本中立接口（与 `message_event_publisher.dart`
/// 同构），不互相 import 实现文件。
library;

/// world 帧投递口（由 `StreamHub` 实现）。
abstract interface class WorldFrameSink {
  /// 把预编码帧交给匹配账号/设备的就绪连接；无匹配连接即丢弃（不缓冲）。
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  });
}

/// world 同步服务的传输侧端口（由 world 模块的 `WorldSyncService` 实现）。
abstract interface class WorldSyncPort {
  /// 登记传输层的帧投递口。
  void attachSink(WorldFrameSink sink);

  /// R3/W5：连接建立回调；返回分配给该连接的连接代次（controlGen）。连接关闭
  /// 时回传同一代次，旧代次的关闭不得清掉新会话的订阅/占用。
  int onConnectionOpened({required String accountId, required String deviceId});

  /// 连接关闭时剪掉该账号/设备的 world 订阅（并触发交互 claim 释放/离线计数/
  /// 拜访暂停）。[controlGen] 为该连接建立时分配的代次；缺省按当前代次处理。
  void onConnectionClosed({
    required String accountId,
    required String deviceId,
    int? controlGen,
  });
}