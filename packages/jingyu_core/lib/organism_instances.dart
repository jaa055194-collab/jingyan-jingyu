/// O3 prototype: canonical instance resolution, idempotent synthetic
/// initialization receipts, and read-only audience-cropped scene projections.
///
/// Isolated pure-Dart sample. There is no host/SQLite/profile creation, no
/// production viewRev/cursor, no real A1/W1 binding, no recovery, no real
/// device and no DSH/Agent wiring. A1 visible references and W1 authorized
/// scenes enter only through the synthetic ports below; all fixture values
/// are synthetic and those dependencies stay unverified. O2 [Instance] /
/// [CapabilityRegistry] and the T1 [RequestTimeSnapshot] are reused as-is.
///
/// Revision model (O1 G-18): `personaRev` is the P0/P1 identity revision,
/// `liveRevision` is the P2 live-state revision, `authEpoch` is the synthetic
/// grant epoch, and `viewRev` is a per-view recomputation counter (not a
/// production cursor).
///
/// Audience model (O1 G-12): [SceneView] is the public group/visitor DTO and
/// has no instance identity, persona card, personaRev/liveRevision/authEpoch,
/// authorization evidence, occupant identity or ledger members at all.
/// [OwnerSceneView] adds those owner-only members. Cropping is a property of
/// the object, not only of its JSON rendering.
library;

import 'organism_capabilities.dart';
import 'request_time.dart';

/// Synthetic identity row (`ai_profile` + `account` + `ai_operator`).
final class IdentityRecord {
  const IdentityRecord({
    required this.ownerId,
    required this.aiProfileId,
    required this.aiAccountId,
    this.bound = true,
    this.ownerDisabled = false,
    this.aiDisabled = false,
  });
  final String ownerId;
  final String aiProfileId;
  final String aiAccountId;
  final bool bound;
  final bool ownerDisabled;
  final bool aiDisabled;
}

typedef Resolution = ({Instance? instance, String? reason});

/// Resolves the canonical instance from the authenticated owner principal and
/// the profile id only. Card names, template digests and client-presented
/// resident/account ids are never identity evidence. Every failure is closed
/// and externally uniform: `not_found` (O1 §4.4 non-owner 404) whether the
/// profile is unknown, owned by someone else, disabled, unbound, rebound,
/// ambiguous, or the presented ids are forged, so callers cannot distinguish
/// existence. Only blank/malformed input reports `invalid_id`.
final class InstanceResolver {
  InstanceResolver(Iterable<IdentityRecord> records)
    : _records = List.unmodifiable(records);
  final List<IdentityRecord> _records;

  Resolution resolve({
    required String principalOwnerId,
    required String aiProfileId,
    String? presentedOwnerId,
    String? presentedAiAccountId,
  }) {
    Resolution fail(String reason) => (instance: null, reason: reason);
    if (principalOwnerId.trim().isEmpty || aiProfileId.trim().isEmpty) {
      return fail('invalid_id');
    }
    if (presentedOwnerId != null && presentedOwnerId != principalOwnerId) {
      return fail('not_found');
    }
    final candidates = _records
        .where((r) => r.aiProfileId == aiProfileId)
        .toList();
    final active = candidates
        .where(
          (r) =>
              r.bound &&
              !r.ownerDisabled &&
              !r.aiDisabled &&
              r.ownerId == principalOwnerId,
        )
        .toList();
    if (active.length > 1) return fail('not_found');
    if (active.length == 1) {
      final record = active.single;
      if (record.aiAccountId.trim().isEmpty) return fail('not_found');
      if (presentedAiAccountId != null &&
          presentedAiAccountId != record.aiAccountId) {
        return fail('not_found');
      }
      return (
        instance: (
          ownerId: record.ownerId,
          aiProfileId: record.aiProfileId,
          aiAccountId: record.aiAccountId,
        ),
        reason: null,
      );
    }
    // Unknown, foreign, disabled, unbound and rebound profiles are
    // indistinguishable from the outside (O1 §4.4).
    return fail('not_found');
  }
}

/// Immutable synthetic memory ledger; a new instance always starts empty.
final class MemoryLedger {
  const MemoryLedger._(this.entries);
  static const MemoryLedger empty = MemoryLedger._(<String>[]);
  final List<String> entries;
  bool get isEmpty => entries.isEmpty;
  int get length => entries.length;
  MemoryLedger append(String entry) =>
      MemoryLedger._(List.unmodifiable([...entries, entry]));
}

/// Immutable synthetic goal ledger; a new instance always starts empty.
final class GoalLedger {
  const GoalLedger._(this.entries);
  static const GoalLedger empty = GoalLedger._(<String>[]);
  final List<String> entries;
  bool get isEmpty => entries.isEmpty;
  int get length => entries.length;
  GoalLedger append(String entry) =>
      GoalLedger._(List.unmodifiable([...entries, entry]));
}

typedef Grant = ({bool granted, Preference? preference, int grantVersion});
typedef AuthSnapshot = ({
  Instance instance,
  int authEpoch,
  int personaRev,
  int liveRevision,
  int grantsRevision,
});
typedef ViewStamp = ({
  Instance instance,
  Audience audience,
  int authEpoch,
  int viewRev,
  int personaRev,
});
typedef InitializationReceipt = ({
  String receiptId,
  Instance instance,
  String cardId,
  int personaRev,
  int authEpoch,
  bool created,
  bool copiedTemplate,
  RequestTimeSnapshot asOf,
  int memoryCount,
  int goalCount,
  int grantCount,
});
typedef InitializationResult = ({
  InitializationReceipt? receipt,
  String? reason,
});

final class InitializationRequest {
  const InitializationRequest({
    required this.principalOwnerId,
    required this.aiProfileId,
    required this.requestId,
    required this.cardId,
    required this.temperament,
    required this.asOf,
    this.templateCardId,
    this.presentedOwnerId,
    this.presentedAiAccountId,
  });
  final String principalOwnerId;
  final String aiProfileId;
  final String requestId;
  final String cardId;
  final String temperament;
  final RequestTimeSnapshot asOf;
  final String? templateCardId;
  final String? presentedOwnerId;
  final String? presentedAiAccountId;
}

final class _InstanceState {
  _InstanceState(this.instance, this.cardId, this.temperament);
  final Instance instance;
  String cardId;
  String temperament;
  int personaRev = 1;
  int liveRevision = 1;
  int authEpoch = 1;
  int grantsRevision = 0;
  String activity = 'idle';
  final Map<String, Grant> grants = <String, Grant>{};
  MemoryLedger memory = MemoryLedger.empty;
  GoalLedger goals = GoalLedger.empty;
  final List<String> commitments = <String>[];
}

/// In-memory synthetic instance store. [initialize] is idempotent per
/// `(owner, profile, requestId)` and never resets an existing profile; the
/// remaining methods are synthetic fixture controls, not production writes.
final class InstanceStore {
  InstanceStore(this._resolver);
  final InstanceResolver _resolver;
  final Map<Instance, _InstanceState> _states = <Instance, _InstanceState>{};
  final Map<String, InitializationReceipt> _receipts =
      <String, InitializationReceipt>{};

  int get instanceCount => _states.length;
  bool contains(Instance instance) => _states.containsKey(instance);

  InitializationResult initialize(InitializationRequest request) {
    final resolution = _resolver.resolve(
      principalOwnerId: request.principalOwnerId,
      aiProfileId: request.aiProfileId,
      presentedOwnerId: request.presentedOwnerId,
      presentedAiAccountId: request.presentedAiAccountId,
    );
    final instance = resolution.instance;
    if (instance == null) {
      return (receipt: null, reason: resolution.reason);
    }
    if (request.requestId.trim().isEmpty || request.cardId.trim().isEmpty) {
      return (receipt: null, reason: 'invalid_id');
    }
    final key =
        '${instance.ownerId}|${instance.aiProfileId}|${request.requestId}';
    final replay = _receipts[key];
    if (replay != null) return (receipt: replay, reason: null);
    final existing = _states[instance];
    final state =
        existing ??
        (_states[instance] = _InstanceState(
          instance,
          request.cardId,
          request.temperament,
        ));
    final receipt = (
      receiptId: 'init_$key',
      instance: instance,
      cardId: state.cardId,
      personaRev: state.personaRev,
      authEpoch: state.authEpoch,
      created: existing == null,
      copiedTemplate: existing == null && request.templateCardId != null,
      asOf: request.asOf,
      memoryCount: state.memory.length,
      goalCount: state.goals.length,
      grantCount: state.grants.length,
    );
    _receipts[key] = receipt;
    return (receipt: receipt, reason: null);
  }

  _InstanceState _require(Instance instance) {
    final state = _states[instance];
    if (state == null) throw StateError('Unknown synthetic instance');
    return state;
  }

  MemoryLedger memoryLedger(Instance instance) => _require(instance).memory;
  GoalLedger goalLedger(Instance instance) => _require(instance).goals;
  Map<String, Grant> grantsFor(Instance instance) =>
      Map.unmodifiable(_require(instance).grants);
  List<String> commitmentsFor(Instance instance) =>
      List.unmodifiable(_require(instance).commitments);

  AuthSnapshot authSnapshot(Instance instance) {
    final state = _require(instance);
    return (
      instance: instance,
      authEpoch: state.authEpoch,
      personaRev: state.personaRev,
      liveRevision: state.liveRevision,
      grantsRevision: state.grantsRevision,
    );
  }

  void recordMemory(Instance instance, String entry) {
    final state = _require(instance);
    state.memory = state.memory.append(entry);
  }

  void recordGoal(Instance instance, String goal) {
    final state = _require(instance);
    state.goals = state.goals.append(goal);
  }

  void recordCommitment(Instance instance, String id) =>
      _require(instance).commitments.add(id);

  void setGrant(
    Instance instance,
    String actionId, {
    bool granted = true,
    Preference? preference,
    int grantVersion = 1,
  }) {
    final state = _require(instance);
    state.grants[actionId] = (
      granted: granted,
      preference: preference,
      grantVersion: grantVersion,
    );
    state.grantsRevision++;
  }

  /// P2-only live change: bumps `liveRevision`, never `personaRev`/`authEpoch`.
  void updateLiveState(Instance instance, String activity) {
    final state = _require(instance);
    state.activity = activity;
    state.liveRevision++;
  }

  /// Card edit: bumps only the identity revision. Old card-scoped grants and
  /// overrides are dropped instead of crossing into the new card (CASE-13).
  void editPersona(
    Instance instance, {
    required String cardId,
    required String temperament,
  }) {
    final state = _require(instance);
    state.cardId = cardId;
    state.temperament = temperament;
    state.personaRev++;
    state.grants.clear();
    state.grantsRevision++;
  }

  /// Revocation/rebind: a new epoch starts with no old grants or card state.
  void revokeAuthorization(Instance instance) {
    final state = _require(instance);
    state.authEpoch++;
    state.grants.clear();
    state.grantsRevision++;
  }

  /// A stamped view is usable only inside the epoch that produced it.
  bool isCurrent(ViewStamp stamp) {
    final state = _states[stamp.instance];
    return state != null && state.authEpoch == stamp.authEpoch;
  }
}

/// A1 synthetic visible reference (favorite + source visibility/revision).
typedef VisibleReference = ({
  String referenceId,
  String sourceId,
  bool visible,
  bool channelAllowed,
  int? sourceRevision,
});

abstract interface class VisibleReferencePort {
  Iterable<VisibleReference> referencesFor(Instance instance);
}

final class SyntheticVisibleReferences implements VisibleReferencePort {
  SyntheticVisibleReferences(this._values);
  final Map<Instance, List<VisibleReference>> _values;
  @override
  Iterable<VisibleReference> referencesFor(Instance instance) =>
      _values[instance] ?? const <VisibleReference>[];
}

/// W1 synthetic authorized scene: public seat facts plus the private anchor
/// and occupant identities. `cursor == null` means the source is unknown.
typedef SceneAnchor = ({String seatId, String roomId});
typedef AuthorizedSeat = ({
  String seatId,
  String roomId,
  bool? occupied,
  int? objectVersion,
  String? occupantId,
});
typedef AuthorizedScene = ({
  String spaceId,
  SceneAnchor? anchor,
  List<AuthorizedSeat> seats,
  int? cursor,
});

abstract interface class AuthorizedScenePort {
  AuthorizedScene? sceneFor(Instance instance);
}

final class SyntheticAuthorizedScenes implements AuthorizedScenePort {
  SyntheticAuthorizedScenes(this._scenes);
  final Map<Instance, AuthorizedScene> _scenes;
  @override
  AuthorizedScene? sceneFor(Instance instance) => _scenes[instance];
}

typedef ProjectionResult = ({SceneView? view, String? reason});

final class ProjectionRequest {
  const ProjectionRequest({
    required this.instance,
    required this.audience,
    required this.principalId,
    required this.asOf,
    this.groupId,
    this.expectedAuthEpoch,
  });
  final Instance instance;
  final Audience audience;
  final String principalId;
  final RequestTimeSnapshot asOf;
  final String? groupId;
  final int? expectedAuthEpoch;
}

/// Public time evidence derived from the T1 snapshot. Authorization version
/// and source are deliberately absent: they are owner-only evidence.
final class SceneTimeEvidence {
  SceneTimeEvidence._(RequestTimeSnapshot snapshot)
    : snapshotId = snapshot.snapshotId,
      fixedAtUtc = snapshot.fixedAtUtc,
      ianaZone = snapshot.ianaZone,
      utcOffsetMinutes = snapshot.utcOffsetMinutes,
      localDate = snapshot.localDate,
      localTime = snapshot.localTime,
      weekdayLabel = snapshot.weekdayLabel,
      timeZoneEvidence = snapshot.timeZoneEvidence;

  final String snapshotId;
  final DateTime fixedAtUtc;
  final String? ianaZone;
  final int? utcOffsetMinutes;
  final String? localDate;
  final String? localTime;
  final String? weekdayLabel;
  final TimeZoneEvidence timeZoneEvidence;

  Map<String, Object?> toJson() => {
    'snapshotId': snapshotId,
    'fixedAtUtc': fixedAtUtc.toIso8601String(),
    'ianaZone': ianaZone,
    'utcOffsetMinutes': utcOffsetMinutes,
    'localDate': localDate,
    'localTime': localTime,
    'weekday': weekdayLabel,
    'timeZoneEvidence': timeZoneEvidence.name,
  };
}

/// Public seat fact. Occupant identity is not a member of this type, so no
/// audience can read it back out of a projection by accident.
typedef SeatFact = ({
  String seatId,
  String roomId,
  bool? occupied,
  int? objectVersion,
});

/// Public, read-only scene projection shared by every audience. Group and
/// visitor views are instances of this type only: there is no instance id,
/// persona card/revision, live revision, auth epoch, authorization evidence,
/// private position, close reason or ledger to read.
class SceneView {
  SceneView._({
    required this.audience,
    required this.groupId,
    required this.viewRev,
    required SceneTimeEvidence time,
    required this.sceneAuthorized,
    required this.seats,
    required this.cursors,
  }) : _time = time;

  final Audience audience;
  final String? groupId;

  /// Synthetic per-view recomputation counter, not a production cursor.
  final int viewRev;
  final SceneTimeEvidence _time;

  /// Fixed time evidence (T1), without authorization version/source.
  SceneTimeEvidence get time => _time;
  final bool sceneAuthorized;

  /// Public seat facts; unknown occupancy/version stays null.
  final List<SeatFact> seats;

  /// Public source cursors only (`world`); null means unknown.
  final Map<String, int?> cursors;

  late final Map<String, Object?> facts = Map.unmodifiable(buildFacts());
  Map<String, Object?> toCardJson() => {'surface': 'card', 'facts': facts};
  Map<String, Object?> toModelJson() => {'surface': 'model', 'facts': facts};

  Map<String, Object?> buildFacts() => <String, Object?>{
    'audience': audience.name,
    if (groupId != null) 'groupId': groupId,
    'viewRev': viewRev,
    'asOf': time.toJson(),
    'cursors': cursors,
    'sceneAuthorized': sceneAuthorized,
    'seats': [
      for (final seat in seats)
        {
          'seatId': seat.seatId,
          'roomId': seat.roomId,
          'occupied': seat.occupied,
          'objectVersion': seat.objectVersion,
        },
    ],
  };
}

/// Owner-audience projection: adds the private identity, card, revisions,
/// authorization evidence, ledgers and O2 four-state decisions. Card and model
/// surfaces render the same [facts] from this one view.
final class OwnerSceneView extends SceneView {
  OwnerSceneView._({
    required super.audience,
    required super.groupId,
    required super.viewRev,
    required super.time,
    required super.sceneAuthorized,
    required super.seats,
    required super.cursors,
    required this.instance,
    required this.cardId,
    required this.temperament,
    required this.authEpoch,
    required this.personaRev,
    required this.liveRevision,
    required this.asOf,
    required this.anchor,
    required this.capabilities,
    required this.capabilitySnapshots,
    required this.memory,
    required this.goals,
    required this.favoriteIds,
    required this.commitmentIds,
    required this.ownerCloseReasons,
    required this.activity,
    required this.seatOccupants,
  }) : super._();

  final Instance instance;
  final String cardId;
  final String temperament;

  /// Synthetic grant epoch; P0/P1 identity and P2 live revisions stay apart.
  final int authEpoch;
  final int personaRev;
  final int liveRevision;

  /// Full T1 snapshot including owner authorization evidence.
  final RequestTimeSnapshot asOf;

  /// Private position; null means explicitly unknown, never fabricated.
  final SceneAnchor? anchor;
  final List<Decision> capabilities;
  final Map<String, Snapshot> capabilitySnapshots;
  final MemoryLedger memory;
  final GoalLedger goals;
  final List<String> favoriteIds;
  final List<String> commitmentIds;
  final List<String> ownerCloseReasons;
  final String activity;

  /// Owner-only occupant identity per seat (cropped everywhere else).
  final Map<String, String> seatOccupants;

  ViewStamp get stamp => (
    instance: instance,
    audience: audience,
    authEpoch: authEpoch,
    viewRev: viewRev,
    personaRev: personaRev,
  );

  @override
  Map<String, Object?> buildFacts() => <String, Object?>{
    ...super.buildFacts(),
    'instance': {
      'ownerId': instance.ownerId,
      'aiProfileId': instance.aiProfileId,
      'aiAccountId': instance.aiAccountId,
    },
    'authEpoch': authEpoch,
    'personaRev': personaRev,
    'liveRevision': liveRevision,
    'activity': activity,
    'asOf': {...time.toJson(), ..._authorizationEvidence()},
    'anchor': anchor == null
        ? null
        : {'seatId': anchor!.seatId, 'roomId': anchor!.roomId},
    'persona': {
      'cardId': cardId,
      'temperament': temperament,
      'personaRev': personaRev,
    },
    'capabilities': [
      for (final decision in capabilities)
        {
          'actionId': decision.target.actionId,
          'state': decision.state.name,
          'reason': decision.reason,
          'remedy': decision.remedy,
          'viewRev': decision.target.viewRev,
          'grantVersion': decision.target.grantVersion,
        },
    ],
    'seats': [
      for (final seat in seats)
        {
          'seatId': seat.seatId,
          'roomId': seat.roomId,
          'occupied': seat.occupied,
          'objectVersion': seat.objectVersion,
          'occupantId': seatOccupants[seat.seatId],
        },
    ],
    'memory': memory.entries,
    'goals': goals.entries,
    'favorites': favoriteIds,
    'commitments': commitmentIds,
    'ownerCloseReasons': ownerCloseReasons,
  };

  Map<String, Object?> _authorizationEvidence() => {
    'authorizationVersion': asOf.authorizationVersion,
    'authorizationSource': asOf.authorizationSource,
  };
}

/// Read-only projector. Views are cached per `(instance, audience, group)` and
/// recomputed only when a fact visible to that audience changes: a P2 live or
/// private persona change touches owner views only, while an auth epoch change
/// invalidates every audience. Occupant identity never joins a non-owner
/// fingerprint, so a private occupant change cannot leak via `viewRev`.
final class SceneProjector {
  SceneProjector({
    required InstanceStore store,
    required CapabilityRegistry capabilities,
    required VisibleReferencePort references,
    required AuthorizedScenePort scenes,
    Map<String, Set<String>> groups = const {},
  }) : _store = store,
       _capabilities = capabilities,
       _references = references,
       _scenes = scenes,
       _groups = groups;

  final InstanceStore _store;
  final CapabilityRegistry _capabilities;
  final VisibleReferencePort _references;
  final AuthorizedScenePort _scenes;
  final Map<String, Set<String>> _groups;
  final Map<String, ({String fingerprint, SceneView view})> _cache = {};
  final Map<String, int> _revisions = {};

  ProjectionResult project(ProjectionRequest request) {
    final state = _store._states[request.instance];
    if (state == null) return (view: null, reason: 'not_found');
    final instance = request.instance;
    final audience = request.audience;
    // Access failures share the resolver's uniform non-disclosing reason;
    // only the owner's own epoch staleness is reported distinctly.
    switch (audience) {
      case Audience.owner:
        if (request.principalId != instance.ownerId) {
          return (view: null, reason: 'not_found');
        }
      case Audience.group:
        final members = _groups[request.groupId];
        if (members == null || !members.contains(request.principalId)) {
          return (view: null, reason: 'not_found');
        }
        if (!members.contains(instance.aiAccountId)) {
          return (view: null, reason: 'not_found');
        }
      case Audience.visitor:
        if (request.principalId == instance.ownerId) {
          return (view: null, reason: 'not_found');
        }
    }
    final expected = request.expectedAuthEpoch;
    if (expected != null && expected != state.authEpoch) {
      return (view: null, reason: 'stale_epoch');
    }
    final scene = _scenes.sceneFor(instance);
    final references = _references.referencesFor(instance).toList();
    final key =
        '${instance.ownerId}|${instance.aiProfileId}|${audience.name}|'
        '${request.groupId ?? ''}';
    final fingerprint = _fingerprint(request, state, scene, references);
    final cached = _cache[key];
    if (cached != null && cached.fingerprint == fingerprint) {
      return (view: cached.view, reason: null);
    }
    final viewRev = (_revisions[key] ?? 0) + 1;
    _revisions[key] = viewRev;
    final view = _build(request, state, scene, references, viewRev);
    _cache[key] = (fingerprint: fingerprint, view: view);
    return (view: view, reason: null);
  }

  String _fingerprint(
    ProjectionRequest request,
    _InstanceState state,
    AuthorizedScene? scene,
    List<VisibleReference> references,
  ) {
    // Only public facts join a group/visitor fingerprint: private persona,
    // ledger or occupant changes must not recompute (and thereby reveal
    // themselves to) non-owner views. Auth epoch changes still invalidate
    // every audience.
    final buffer = StringBuffer()
      ..write('${state.authEpoch}|')
      ..write(request.asOf.snapshotId)
      ..write('|')
      ..write(
        scene == null
            ? 'no-scene'
            : '${scene.cursor};${scene.seats.map((s) => '${s.seatId}:${s.occupied}:${s.objectVersion}').join(',')}',
      );
    if (request.audience == Audience.owner) {
      buffer
        ..write('|${state.personaRev}|${state.liveRevision}|')
        ..write('${state.grantsRevision}|')
        ..write('${state.cardId}|${state.temperament}|${state.activity}|')
        ..write('${scene?.anchor?.seatId}|${scene?.anchor?.roomId}|')
        ..write(
          scene?.seats.map((s) => '${s.seatId}:${s.occupantId}').join(','),
        )
        ..write('|')
        ..write(state.memory.entries.join(','))
        ..write('|')
        ..write(state.goals.entries.join(','))
        ..write('|')
        ..write(state.commitments.join(','))
        ..write('|')
        ..write(
          references
              .map(
                (r) =>
                    '${r.referenceId}:${r.visible}:${r.channelAllowed}:${r.sourceRevision}',
              )
              .join(','),
        );
    }
    return buffer.toString();
  }

  SceneView _build(
    ProjectionRequest request,
    _InstanceState state,
    AuthorizedScene? scene,
    List<VisibleReference> references,
    int viewRev,
  ) {
    final seats = List<SeatFact>.unmodifiable([
      for (final seat in scene?.seats ?? const <AuthorizedSeat>[])
        (
          seatId: seat.seatId,
          roomId: seat.roomId,
          occupied: seat.occupied,
          objectVersion: seat.objectVersion,
        ),
    ]);
    final time = SceneTimeEvidence._(request.asOf);
    if (request.audience != Audience.owner) {
      return SceneView._(
        audience: request.audience,
        groupId: request.groupId,
        viewRev: viewRev,
        time: time,
        sceneAuthorized: scene != null,
        seats: seats,
        cursors: Map.unmodifiable(<String, int?>{'world': scene?.cursor}),
      );
    }
    final decisions = _decisions(request, state, scene, references, viewRev);
    final favoriteGranted = state.grants['favorite.read']?.granted == true;
    return OwnerSceneView._(
      audience: request.audience,
      groupId: request.groupId,
      viewRev: viewRev,
      time: time,
      sceneAuthorized: scene != null,
      seats: seats,
      cursors: Map.unmodifiable(<String, int?>{
        'world': scene?.cursor,
        'references': references.isEmpty
            ? null
            : references.first.sourceRevision,
        'memory': state.memory.length,
        'goals': state.goals.length,
        'grants': state.grantsRevision,
      }),
      instance: request.instance,
      cardId: state.cardId,
      temperament: state.temperament,
      authEpoch: state.authEpoch,
      personaRev: state.personaRev,
      liveRevision: state.liveRevision,
      asOf: request.asOf,
      anchor: scene?.anchor,
      capabilities: decisions.decisions,
      capabilitySnapshots: decisions.snapshots,
      memory: state.memory,
      goals: state.goals,
      favoriteIds: List.unmodifiable([
        if (favoriteGranted)
          for (final reference in references)
            if (reference.visible && reference.channelAllowed)
              reference.referenceId,
      ]),
      commitmentIds: List.unmodifiable(state.commitments),
      ownerCloseReasons: List.unmodifiable([
        for (final entry in state.grants.entries)
          if (entry.value.preference == Preference.disabled)
            'owner_disabled:${entry.key}',
      ]),
      activity: state.activity,
      seatOccupants: Map.unmodifiable({
        for (final seat in scene?.seats ?? const <AuthorizedSeat>[])
          if (seat.occupantId != null) seat.seatId: seat.occupantId!,
      }),
    );
  }

  ({List<Decision> decisions, Map<String, Snapshot> snapshots}) _decisions(
    ProjectionRequest request,
    _InstanceState state,
    AuthorizedScene? scene,
    List<VisibleReference> references,
    int viewRev,
  ) {
    final now = request.asOf.fixedAtUtc;
    final expiresAt = now.add(const Duration(minutes: 5));
    final decisions = <Decision>[];
    final snapshots = <String, Snapshot>{};
    for (final action in _capabilities.discover(Audience.owner)) {
      final target = _targetFor(action, state, scene, references);
      if (target == null) continue;
      final grant = state.grants[action.id];
      final snapshot = (
        target: (
          instance: request.instance,
          audience: Audience.owner,
          actionId: action.id,
          actionVersion: action.version,
          objectId: target.objectId,
          objectVersion: target.objectVersion,
          grantVersion: grant?.grantVersion ?? 0,
          viewRev: viewRev,
        ),
        preference: grant?.preference,
        granted: grant?.granted,
        policyAllowed: true,
        visible: target.visible,
        facts: target.facts,
        expiresAt: expiresAt,
      );
      final decision = _capabilities.describe(request.instance, snapshot, now);
      if (decision == null) continue;
      snapshots[action.id] = snapshot;
      decisions.add(decision);
    }
    return (
      decisions: List.unmodifiable(decisions),
      snapshots: Map.unmodifiable(snapshots),
    );
  }

  /// Maps one O2 action onto its synthetic object/facts. A missing authorized
  /// scene or visible reference hides the action instead of inventing facts;
  /// a missing source/object version becomes 0, which O2 rejects as stale.
  ({String objectId, int objectVersion, bool visible, Map<String, bool> facts})?
  _targetFor(
    Capability action,
    _InstanceState state,
    AuthorizedScene? scene,
    List<VisibleReference> references,
  ) {
    switch (action.id) {
      case 'voice.listen':
        return (
          objectId: 'microphone',
          objectVersion: state.liveRevision,
          visible: true,
          facts: const {'microphone': true, 'inputDevice': true, 'asr': true},
        );
      case 'voice.read':
        return (
          objectId: 'playback',
          objectVersion: state.liveRevision,
          visible: true,
          facts: const {
            'legalContent': true,
            'voiceModel': true,
            'voice': true,
            'quota': true,
            'playback': true,
          },
        );
      case 'favorite.read':
        if (references.isEmpty) return null;
        final reference = references.first;
        return (
          objectId: reference.referenceId,
          objectVersion: reference.sourceRevision ?? 0,
          visible: reference.visible,
          facts: {
            'sourceVisible': reference.visible,
            'channelAllowed': reference.channelAllowed,
          },
        );
      case 'world.sit':
        final seats = scene?.seats;
        if (seats == null || seats.isEmpty) return null;
        final candidate = seats.firstWhere(
          (seat) => seat.occupied == false,
          orElse: () => seats.first,
        );
        return (
          objectId: candidate.seatId,
          objectVersion: candidate.objectVersion ?? 0,
          visible: true,
          facts: {'sameRoom': true, 'free': candidate.occupied == false},
        );
      default:
        return null;
    }
  }
}
