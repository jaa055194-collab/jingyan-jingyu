/// 世界模块与 organism 之间的中立动作回执契约。
///
/// world/** 只依赖本共享端口，不反向 import ai/organism/**。业务修订固定为
/// planned=1、in_progress=2、result_unknown=3、failed=4、completed=5；
/// `instance_seq` 只负责提交/重放顺序，绝不代替业务修订。
library;

import '../../storage/database.dart';

abstract final class WorldActionEvidenceState {
  static const String planned = 'planned';
  static const String inProgress = 'in_progress';
  static const String completed = 'completed';
  static const String failed = 'failed';
  static const String resultUnknown = 'result_unknown';

  static int revisionOf(String state) => switch (state) {
    planned => 1,
    inProgress => 2,
    resultUnknown => 3,
    failed => 4,
    completed => 5,
    _ => throw ArgumentError.value(state, 'state', 'Unknown world evidence state'),
  };

  static String? forRevision(int revision) => switch (revision) {
    1 => planned,
    2 => inProgress,
    3 => resultUnknown,
    4 => failed,
    5 => completed,
    _ => null,
  };
}

abstract final class WorldActionOperation {
  static const String action = 'action';
  static const String journey = 'journey';
  static const String interact = 'interact';
}

abstract final class WorldActionStableId {
  static String action(String actionId) => 'action:$actionId';
  static String journey(String journeyId) => 'journey:$journeyId';
  static String interact({
    required String actorId,
    required String deviceKey,
    required String commandId,
  }) => 'interact:$actorId:$deviceKey:$commandId';
}

/// 一次世界操作的单个证据修订。载荷仅含稳定结构化标签/原因码。
final class WorldActionEvidenceEvent {
  const WorldActionEvidenceEvent({
    required this.actorId,
    required this.operation,
    required this.stableSourceId,
    required this.state,
    required this.occurredAt,
    this.payload = const <String, Object?>{},
    this.causeId,
  });

  factory WorldActionEvidenceEvent.action({
    required String actionId,
    required String actorId,
    required String state,
    required DateTime occurredAt,
    Map<String, Object?> payload = const <String, Object?>{},
  }) => WorldActionEvidenceEvent(
    actorId: actorId,
    operation: WorldActionOperation.action,
    stableSourceId: WorldActionStableId.action(actionId),
    state: state,
    occurredAt: occurredAt,
    payload: payload,
  );

  factory WorldActionEvidenceEvent.journey({
    required String journeyId,
    required String actorId,
    required String state,
    required DateTime occurredAt,
    Map<String, Object?> payload = const <String, Object?>{},
  }) => WorldActionEvidenceEvent(
    actorId: actorId,
    operation: WorldActionOperation.journey,
    stableSourceId: WorldActionStableId.journey(journeyId),
    state: state,
    occurredAt: occurredAt,
    payload: payload,
  );

  factory WorldActionEvidenceEvent.interact({
    required String actorId,
    required String deviceKey,
    required String commandId,
    required String state,
    required DateTime occurredAt,
    Map<String, Object?> payload = const <String, Object?>{},
    String? causeId,
  }) => WorldActionEvidenceEvent(
    actorId: actorId,
    operation: WorldActionOperation.interact,
    stableSourceId: WorldActionStableId.interact(
      actorId: actorId,
      deviceKey: deviceKey,
      commandId: commandId,
    ),
    state: state,
    occurredAt: occurredAt,
    payload: payload,
    causeId: causeId,
  );

  /// 世界中的 AI account；人类访客/其他账号不会解析成本 AI 的档案。
  final String actorId;
  final String operation;
  final String stableSourceId;
  final String state;
  final DateTime occurredAt;
  final Map<String, Object?> payload;

  /// W4 自动占座指向 `action:<parentActionId>`。
  final String? causeId;

  String get kind => 'world.$operation.$state';
  int get sourceRevision => WorldActionEvidenceState.revisionOf(state);
}

/// SQLite 事务的最小中立端口；避免向 world 暴露 organism 或存储实现。
abstract interface class WorldActionEventTx {
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const <Object?>[],
  ]);
  Future<int> execute(String sql, [List<Object?> args = const <Object?>[]]);
}

final class WorldActionEventTxAdapter implements WorldActionEventTx {
  const WorldActionEventTxAdapter(this._tx);
  final Tx _tx;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const <Object?>[],
  ]) => _tx.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const <Object?>[]]) =>
      _tx.execute(sql, args);
}

typedef WorldActionEventHook =
    Future<void> Function(WorldActionEvidenceEvent event);
typedef WorldActionEventInTxHook =
    Future<void> Function(
      WorldActionEventTx tx,
      WorldActionEvidenceEvent event,
    );
typedef WorldActionRecoveryHook =
    Future<void> Function(WorldActionEventTx tx, DateTime occurredAt);
