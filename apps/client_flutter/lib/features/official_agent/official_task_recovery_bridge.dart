import 'package:flutter/services.dart';

import 'official_runtime_models.dart';
import 'official_task_recovery.dart';

/// Flutter client for the R3/G5 on-device scheduling bridge
/// (`jingyu/agent_task_recovery`).
///
/// It only plans/persists task rows and resume confirmations; it never starts,
/// stops or enables the DSH runtime (that stays on `jingyu/official_runtime`).
/// Missing channels surface as [OfficialRuntimeException] so the coordinator can
/// degrade honestly (for example on tests or older native builds).
class MethodChannelOfficialTaskRecoveryBridge
    implements OfficialTaskRecoveryBridge, OfficialTaskCheckpointPort {
  MethodChannelOfficialTaskRecoveryBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'jingyu/agent_task_recovery';

  final MethodChannel _channel;

  Future<Object?> _invoke(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on PlatformException catch (error) {
      throw OfficialRuntimeException(
        error.code,
        error.message ?? '本机任务恢复调用失败',
      );
    } on MissingPluginException {
      throw const OfficialRuntimeException(
        'runtime_unavailable',
        '本机任务恢复通道不可用',
      );
    }
  }

  @override
  Future<void> publishSnapshot({
    required Map<String, Object?> snapshot,
  }) async {
    await _invoke('publishSnapshot', <String, Object?>{'snapshot': snapshot});
  }

  @override
  Future<AgentRecoveryPlan> plan({
    required String? phase,
    required bool authorizationValid,
  }) async {
    final raw = await _invoke('plan', <String, Object?>{
      'phase': phase ?? '',
      'authorizationValid': authorizationValid,
    });
    return AgentRecoveryPlan.fromMap(raw);
  }

  @override
  Future<bool> showTaskNotification(AgentTaskNotice notice) async {
    final raw = await _invoke('showNotification', <String, Object?>{
      'notice': <String, Object?>{
        'kind': switch (notice.kind) {
          AgentTaskNoticeKind.approval => 'approval',
          AgentTaskNoticeKind.resume => 'resume',
          AgentTaskNoticeKind.pendingSlots => 'pending_slots',
        },
        'rowKey': notice.rowKey,
        'intentKey': notice.intentKey,
        'accountId': notice.accountId,
        'revision': notice.revision,
        'runId': notice.runId ?? '',
        'scheduleId': notice.scheduleId ?? '',
        'sessionId': notice.sessionId ?? '',
        'slotId': notice.slotId ?? '',
        'title': notice.title,
        'body': notice.body,
      },
    });
    return raw == true;
  }

  @override
  Future<void> cancelTaskNotification(String rowKey) async {
    await _invoke('cancelNotification', <String, Object?>{'rowKey': rowKey});
  }

  @override
  Future<OfficialResumeReference?> savedResumeReference() async {
    final raw = await _invoke('savedResumeReference');
    if (raw is! Map) return null;
    final sessionId = raw['sessionId'];
    final slotId = raw['slotId'];
    final revision = raw['revision'];
    final generation = raw['generation'];
    final hasSession = sessionId is String && sessionId.isNotEmpty;
    final hasSlot = slotId is String && slotId.isNotEmpty;
    if (!hasSession && !hasSlot) return null;
    return OfficialResumeReference(
      sessionId: hasSession ? sessionId : null,
      slotId: hasSlot ? slotId : null,
      revision: revision is int && revision > 0 ? revision : 1,
      generation: generation is int ? generation : null,
    );
  }

  /// The existing official page is opened by the runtime callback (the same
  /// `openOfficialUi` API the settings entry uses); this bridge never starts
  /// the runtime. Kept as a no-op fallback for callers without a callback.
  @override
  Future<Map<String, Object?>?> confirmSlotResume({
    required String slotId,
    required String sessionId,
    required String? phase,
    required bool authorizationValid,
    required int expectedRevision,
  }) async {
    final raw = await _invoke('confirmSlotResume', <String, Object?>{
      'slotId': slotId,
      'sessionId': sessionId,
      'phase': phase ?? '',
      'authorizationValid': authorizationValid,
      'expectedRevision': expectedRevision,
    });
    if (raw is! Map) return null;
    return <String, Object?>{for (final entry in raw.entries) '${entry.key}': entry.value};
  }

  @override
  Future<void> cancelSlotResume(String slotId) async {
    await _invoke('cancelSlotResume', <String, Object?>{'slotId': slotId});
  }

  @override
  Future<void> openOfficialUi() async {}

  @override
  Future<void> setCompensationEnabled(bool enabled) async {
    await _invoke('setCompensationEnabled', <String, Object?>{
      'enabled': enabled,
    });
  }

  /// R3/G7: migratable task checkpoints (no execution lease, no confirmation).
  /// Native implementations that do not provide `exportCheckpoints` surface
  /// [OfficialRuntimeException] so the caller treats the domain as skipped.
  @override
  Future<List<OfficialTaskCheckpoint>> exportTaskCheckpoints({
    required String ownerAccountId,
  }) async {
    final raw = await _invoke('exportCheckpoints', <String, Object?>{
      'ownerAccountId': ownerAccountId,
    });
    if (raw is! List) return const <OfficialTaskCheckpoint>[];
    return <OfficialTaskCheckpoint>[
      for (final item in raw) OfficialTaskCheckpoint.fromJson(item),
    ];
  }

  @override
  Future<int> importTaskCheckpoints({
    required String ownerAccountId,
    required String batchId,
    required List<OfficialTaskCheckpoint> checkpoints,
  }) async {
    final raw = await _invoke('importCheckpoints', <String, Object?>{
      'ownerAccountId': ownerAccountId,
      'batchId': batchId,
      'checkpoints': <Object?>[
        for (final checkpoint in checkpoints) checkpoint.toJson(),
      ],
    });
    if (raw is int && raw >= 0) return raw;
    if (raw is Map && raw['imported'] is int) {
      final imported = raw['imported']! as int;
      return imported < 0 ? 0 : imported;
    }
    return checkpoints.length;
  }

  @override
  Future<void> purgeTaskCheckpoints({
    required String ownerAccountId,
    String? aiProfileId,
  }) async {
    await _invoke('purgeCheckpoints', <String, Object?>{
      'ownerAccountId': ownerAccountId,
      'aiProfileId': aiProfileId ?? '',
    });
  }
}
