enum Availability {
  available,
  confirmationRequired,
  ownerDisabled,
  unavailable,
}

enum Preference { allow, ask, disabled }

enum Audience { owner, group, visitor }

enum ActionRole { self, onBehalf, explain, independentAgent }

typedef Instance = ({String ownerId, String aiProfileId, String aiAccountId});
typedef Observation = ({
  String event,
  String objectType,
  Set<String> conditions,
});
typedef Execution = ({
  String port,
  String argument,
  String receipt,
  String cancel,
  String nextEvent,
});

final class Capability {
  const Capability(
    this.id,
    this.purpose,
    this.when,
    this.observation,
    this.execution, {
    this.version = 1,
    this.role = ActionRole.self,
    this.defaultPreference = Preference.ask,
  });
  final String id, purpose, when;
  final int version;
  final ActionRole role;
  final Preference defaultPreference;
  final Observation observation;
  final Execution execution;
}

const scenarioActions = [
  Capability(
    'voice.listen',
    '语音输入',
    '主人发言',
    (
      event: 'microphone.changed',
      objectType: 'utterance',
      conditions: {'microphone', 'inputDevice', 'asr'},
    ),
    (
      port: 'capture',
      argument: 'utteranceId',
      receipt: 'finalTranscript',
      cancel: 'stopCapture',
      nextEvent: 'utterance.final',
    ),
  ),
  Capability(
    'voice.read',
    '朗读',
    '文字或最终转写请求',
    (
      event: 'playback.changed',
      objectType: 'content',
      conditions: {'legalContent', 'voiceModel', 'voice', 'quota', 'playback'},
    ),
    (
      port: 'play',
      argument: 'contentRef',
      receipt: 'playbackCompleted',
      cancel: 'stopPlayback',
      nextEvent: 'progress.changed',
    ),
  ),
  Capability(
    'favorite.read',
    '读取私人收藏',
    '主人指定收藏',
    (
      event: 'source.changed',
      objectType: 'favorite',
      conditions: {'sourceVisible', 'channelAllowed'},
    ),
    (
      port: 'resolveFavorite',
      argument: 'favoriteId',
      receipt: 'verifiedSource',
      cancel: 'discard',
      nextEvent: 'content.ready',
    ),
    role: ActionRole.explain,
  ),
  Capability(
    'world.sit',
    '落座',
    '同房间陪伴',
    (
      event: 'seat.changed',
      objectType: 'seat',
      conditions: {'sameRoom', 'free'},
    ),
    (
      port: 'sit',
      argument: 'seatId',
      receipt: 'occupiedBySelf',
      cancel: 'release',
      nextEvent: 'position.changed',
    ),
  ),
];

typedef Target = ({
  Instance instance,
  Audience audience,
  String actionId,
  int actionVersion,
  String objectId,
  int objectVersion,
  int grantVersion,
  int viewRev,
});

/// A null preference represents a legacy card with no override.
typedef Snapshot = ({
  Target target,
  Preference? preference,
  bool? granted,
  bool? policyAllowed,
  bool? visible,
  Map<String, bool> facts,
  DateTime expiresAt,
});
typedef Decision = ({
  Target target,
  Availability state,
  String reason,
  String? remedy,
  DateTime expiresAt,
});

final class CapabilityRegistry {
  CapabilityRegistry(Iterable<Capability> actions) {
    for (final action in actions) {
      if (action.id.trim().isEmpty ||
          action.version < 1 ||
          _actions.containsKey(action.id)) {
        throw ArgumentError('Invalid or duplicate action');
      }
      _actions[action.id] = action;
    }
  }
  final _actions = <String, Capability>{};

  /// These first private scenarios have no group or visitor projection.
  Iterable<Capability> discover(Audience audience) =>
      audience == Audience.owner ? _actions.values : const [];

  Decision? describe(Instance instance, Snapshot snapshot, DateTime now) {
    final t = snapshot.target;
    final action = _actions[t.actionId];
    if (action == null ||
        instance != t.instance ||
        t.audience != Audience.owner ||
        snapshot.visible != true ||
        [
          instance.ownerId,
          instance.aiProfileId,
          instance.aiAccountId,
          t.objectId,
        ].any((id) => id.trim().isEmpty)) {
      return null;
    }
    Decision result(Availability state, String reason, [String? remedy]) => (
      target: t,
      state: state,
      reason: reason,
      remedy: remedy,
      expiresAt: snapshot.expiresAt,
    );
    Decision blocked(String reason) =>
        result(Availability.unavailable, reason, 'refresh');
    if (t.actionVersion != action.version) {
      return blocked('unsupported_version');
    }
    final preference = snapshot.preference ?? action.defaultPreference;
    if (preference == Preference.disabled) {
      return result(Availability.ownerDisabled, 'owner_disabled', 'settings');
    }
    if (!now.isBefore(snapshot.expiresAt) ||
        t.viewRev < 1 ||
        t.objectVersion < 1) {
      return blocked('stale_view');
    }
    if (snapshot.granted != true || t.grantVersion < 1) {
      return blocked('grant_required');
    }
    if (snapshot.policyAllowed != true) return blocked('policy_blocked');
    for (final condition in action.observation.conditions) {
      if (snapshot.facts[condition] != true) return blocked(condition);
    }
    if (preference == Preference.ask) {
      return result(
        Availability.confirmationRequired,
        'approval_required',
        'confirm',
      );
    }
    return result(Availability.available, 'ready');
  }

  /// O1 explain actions use a read-only port. Self and delegated actions
  /// submit effects. Independent agents use their own execution context.
  /// Host supplies a fresh snapshot and verified approval per operation.
  /// Admission alone cannot supply the execution port's completion receipt.
  bool canSubmit({
    required Target request,
    required String operationId,
    required Snapshot current,
    required DateTime now,
    bool readOnly = false,
    ({Target target, String operationId})? approval,
  }) {
    if (operationId.trim().isEmpty || current.target != request) return false;
    final role = _actions[request.actionId]?.role;
    if (role == null ||
        role == ActionRole.independentAgent ||
        readOnly != (role == ActionRole.explain)) {
      return false;
    }
    final state = describe(request.instance, current, now)?.state;
    return state == Availability.available ||
        (state == Availability.confirmationRequired &&
            approval == (target: request, operationId: operationId));
  }
}
