import 'package:jingyu_core/jingyu_core.dart';

import 'pathfinding.dart';
import 'presence.dart';

/// Public journey states exposed by the world journey routes.
enum JourneyStatus {
  enRoute('en_route'),
  strolling('strolling'),
  returning('returning'),
  arrived('arrived'),
  denied('denied'),
  timedOut('timed_out'),
  completed('completed');

  const JourneyStatus(this.wire);
  final String wire;
}

/// Host-owned journey metadata. Coordinates and client-supplied timing are never
/// part of this snapshot; clients observe movement through PresenceService.
final class WorldJourney {
  const WorldJourney({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.location,
    required this.status,
    required this.updatedAt,
    this.visitId,
  });

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final VisitLocation location;
  final JourneyStatus status;
  final DateTime updatedAt;
  final String? visitId;

  Map<String, Object?> toJson() => <String, Object?>{
    'journeyId': journeyId,
    'residentId': residentId,
    'hostOwnerId': hostOwnerId,
    'location': location.wire,
    'status': status.wire,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (visitId != null) 'visitId': visitId,
  };
}

enum _JourneyKind { visit, stroll }

final class _JourneyState {
  _JourneyState({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.homeSpaceId,
    required this.location,
    required this.invitationToken,
    required this.kind,
    required this.path,
    required this.status,
  }) : totalDistance = _pathDistance(path);

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final String homeSpaceId;
  final VisitLocation location;
  final String? invitationToken;
  final _JourneyKind kind;
  final List<Waypoint> path;
  final double totalDistance;

  JourneyStatus status;
  String? visitId;
  DateTime updatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  double distance = 0;
  int direction = 1;
  bool active = true;
  bool arrivalAttempted = false;
  Duration activeTime = Duration.zero;

  WorldJourney snapshot() => WorldJourney(
    journeyId: journeyId,
    residentId: residentId,
    hostOwnerId: hostOwnerId,
    location: location,
    status: status,
    updatedAt: updatedAt,
    visitId: visitId,
  );
}

/// Runs server-authoritative movement at 4 Hz over the existing A* result.
///
/// State is intentionally process-local: a host restart loses active journey
/// cursors (the durable presence snapshot remains). There is no wall-clock
/// catch-up. Offline time and timer delays never turn into extra movement.
final class WorldJourneyService implements AiLifeJourneyService {
  WorldJourneyService({required this.presence, required this.clock});

  final PresenceService presence;
  final Clock clock;

  static const Duration tickInterval = Duration(milliseconds: 250);
  static const double _metersPerSecond = 4;
  static const Duration _activeDeadline = Duration(minutes: 2);

  final Map<String, _JourneyState> _journeys = <String, _JourneyState>{};
  bool _online = true;
  bool _ticking = false;
  int _sequence = 0;

  WorldJourney? current(String residentId) => _journeys[residentId]?.snapshot();

  @override
  bool hasActive(String residentId) => _journeys[residentId]?.active ?? false;

  Future<void> setOnline(bool online) async {
    _online = online;
  }

  /// Starts a visit route. Admission remains deliberately deferred until the
  /// resident reaches the yard/door, where PresenceService applies all rules.
  Future<Result<WorldJourney>> start({
    required String residentId,
    required String hostOwnerId,
    required VisitLocation location,
    required WaypointGraph graph,
    String? invitationToken,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(hostOwnerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad journey id');
    }
    if (hasActive(residentId)) {
      return err(FailureCode.conflict, 'journey already active');
    }
    if (invitationToken != null && invitationToken.isEmpty) {
      return err(FailureCode.invalidArgument, 'bad invitation');
    }
    final from = 'home:$residentId';
    final to = location == VisitLocation.indoor
        ? 'door:$hostOwnerId'
        : 'yard:$hostOwnerId';
    final route = findPath(graph, from: from, to: to);
    if (route.isErr) return Err(route.failureOrNull!);
    final path = _waypoints(graph, route.value.waypointIds);
    if (path == null) {
      return err(FailureCode.invalidArgument, 'invalid journey path');
    }
    if (!_validJourneyPath(path, residentId, hostOwnerId, location)) {
      return err(
        FailureCode.invalidArgument,
        'journey crosses private region before admission',
      );
    }
    final now = clock.now().toUtc();
    final state = _JourneyState(
      journeyId: _newId(),
      residentId: residentId,
      hostOwnerId: hostOwnerId,
      homeSpaceId: residentId,
      location: location,
      invitationToken: invitationToken,
      kind: _JourneyKind.visit,
      path: path,
      status: JourneyStatus.enRoute,
    )..updatedAt = now;
    return _begin(state);
  }

  /// Starts the deterministic, visit-free neighborhood stroll used by the life
  /// presence bridge. The same active-journey guard protects manual visits.
  @override
  Future<Result<WorldJourney>> startStroll({
    required String residentId,
    required String homeSpaceId,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad stroll id');
    }
    if (hasActive(residentId)) {
      return err(FailureCode.conflict, 'journey already active');
    }
    final nodes = <Waypoint>[
      Waypoint(
        id: 'home:$residentId',
        spaceId: homeSpaceId,
        x: 0,
        y: 0,
        z: 0.5,
      ),
      Waypoint(id: 'gate:$residentId', spaceId: homeSpaceId, x: 0, y: 0, z: -7),
      Waypoint(
        id: 'street-gate:$residentId',
        spaceId: 'street',
        x: 0,
        y: 0,
        z: 5,
      ),
      Waypoint(
        id: 'street-walk:$residentId',
        spaceId: 'street',
        x: 6,
        y: 0,
        z: 5,
      ),
    ];
    final built = WaypointGraph.build(
      nodes: nodes,
      edges: [
        WaypointEdge('home:$residentId', 'gate:$residentId'),
        WaypointEdge('gate:$residentId', 'street-gate:$residentId'),
        WaypointEdge('street-gate:$residentId', 'street-walk:$residentId'),
      ],
    );
    if (built.isErr) return Err(built.failureOrNull!);
    final route = findPath(
      built.value,
      from: 'home:$residentId',
      to: 'street-walk:$residentId',
    );
    if (route.isErr) return Err(route.failureOrNull!);
    final path = _waypoints(built.value, route.value.waypointIds);
    if (path == null) {
      return err(FailureCode.invalidArgument, 'invalid stroll path');
    }
    final now = clock.now().toUtc();
    final state = _JourneyState(
      journeyId: _newId(),
      residentId: residentId,
      hostOwnerId: homeSpaceId,
      homeSpaceId: homeSpaceId,
      location: VisitLocation.yard,
      invitationToken: null,
      kind: _JourneyKind.stroll,
      path: path,
      status: JourneyStatus.strolling,
    )..updatedAt = now;
    return _begin(state);
  }

  Future<Result<WorldJourney>> _begin(_JourneyState state) async {
    // Publish the active marker before the first await so concurrent starts for
    // one resident cannot both pass the duplicate guard.
    _journeys[state.residentId] = state;
    final registered = await presence.registerResident(
      residentId: state.residentId,
      homeSpaceId: state.homeSpaceId,
    );
    if (registered.isErr) {
      _journeys.remove(state.residentId);
      return Err(registered.failureOrNull!);
    }
    final start = state.path.first;
    final moved = await presence.move(
      residentId: state.residentId,
      spaceId: start.spaceId,
      position: Position(start.x, start.y, start.z),
      motion: state.kind == _JourneyKind.stroll
          ? PresenceMotion.walk
          : PresenceMotion.idle,
    );
    if (moved.isErr) {
      _journeys.remove(state.residentId);
      return Err(moved.failureOrNull!);
    }
    return Ok(state.snapshot());
  }

  /// Advances every active route by at most one 250 ms step. Calls are
  /// non-reentrant because WorldModule owns one timer and awaits an in-flight
  /// tick before scheduling another.
  Future<void> tick() async {
    if (!_online || _ticking) return;
    _ticking = true;
    try {
      final active = _journeys.values.where((state) => state.active).toList();
      for (final state in active) {
        state.activeTime += tickInterval;
        if (state.direction == 1 && state.activeTime > _activeDeadline) {
          try {
            await presence.recordJourneyTimeout(
              residentId: state.residentId,
              hostOwnerId: state.hostOwnerId,
            );
          } catch (_) {
            // Do not move home silently: retry the required event next tick.
            continue;
          }
          state.direction = -1;
          state.status = state.kind == _JourneyKind.stroll
              ? JourneyStatus.returning
              : JourneyStatus.timedOut;
          state.updatedAt = clock.now().toUtc();
          continue;
        }
        await _advance(state);
      }
    } finally {
      _ticking = false;
    }
  }

  Future<void> _advance(_JourneyState state) async {
    final step = _metersPerSecond * tickInterval.inMilliseconds / 1000;
    final nextDistance = (state.distance + step * state.direction)
        .clamp(0.0, state.totalDistance)
        .toDouble();
    final sample = _sample(state.path, nextDistance);
    final atEnd = state.direction == 1
        ? nextDistance >= state.totalDistance - 1e-9
        : nextDistance <= 1e-9;
    final movingHome = state.direction == -1;
    final moved = await presence.move(
      residentId: state.residentId,
      spaceId: sample.waypoint.spaceId,
      position: Position(sample.x, sample.y, sample.z),
      motion: atEnd && movingHome ? PresenceMotion.idle : PresenceMotion.walk,
    );
    if (moved.isErr) {
      // In particular, an unavailable presence service freezes both the cursor
      // and the public timestamp instead of accumulating missed movement.
      return;
    }
    state.distance = nextDistance;
    state.updatedAt = clock.now().toUtc();
    if (!atEnd) return;

    if (movingHome) {
      state.active = false;
      if (state.kind == _JourneyKind.stroll) {
        state.status = JourneyStatus.completed;
      }
      return;
    }
    if (state.kind == _JourneyKind.stroll) {
      state.direction = -1;
      state.status = JourneyStatus.returning;
      return;
    }
    if (state.arrivalAttempted) return;
    state.arrivalAttempted = true;
    Result<VisitSession> visit;
    try {
      visit = await presence.requestVisit(
        visitorId: state.residentId,
        hostOwnerId: state.hostOwnerId,
        location: state.location,
        invitationToken: state.invitationToken,
      );
    } catch (_) {
      visit = err(FailureCode.unavailable, 'visit unavailable');
    }
    state.updatedAt = clock.now().toUtc();
    if (visit.isOk) {
      state.visitId = visit.value.visitId;
      state.status = JourneyStatus.arrived;
      state.active = false;
    } else {
      // Keep the denied state visible while walking the same path backwards.
      state.status = JourneyStatus.denied;
      state.direction = -1;
    }
  }

  String _newId() =>
      'journey_${clock.now().toUtc().microsecondsSinceEpoch}_${++_sequence}';
}

/// Strict decoder for the client-exported graph. Only route endpoints belonging
/// to the authenticated resident/requested host and namespaced street waypoints
/// are accepted; arbitrary object IDs and client timing controls are rejected.
Result<WaypointGraph> decodeJourneyGraph(
  Object? raw, {
  required String residentId,
  required String hostOwnerId,
  required VisitLocation location,
}) {
  if (raw is! Map) return err(FailureCode.invalidArgument, 'bad graph');
  if (raw.keys.any((key) => key is! String)) {
    return err(FailureCode.invalidArgument, 'bad graph');
  }
  final graph = raw.cast<String, Object?>();
  if (graph.keys.toSet().difference(const {'nodes', 'edges'}).isNotEmpty) {
    return err(FailureCode.invalidArgument, 'bad graph fields');
  }
  final rawNodes = graph['nodes'];
  final rawEdges = graph['edges'];
  if (rawNodes is! List || rawEdges is! List) {
    return err(FailureCode.invalidArgument, 'bad graph collections');
  }
  if (rawNodes.isEmpty || rawNodes.length > 96 || rawEdges.length > 384) {
    return err(FailureCode.invalidArgument, 'graph bounds exceeded');
  }
  final nodes = <Waypoint>[];
  for (final entry in rawNodes) {
    if (entry is! Map || entry.keys.any((key) => key is! String)) {
      return err(FailureCode.invalidArgument, 'bad waypoint');
    }
    final node = entry.cast<String, Object?>();
    if (node.keys.toSet().difference(const {
      'id',
      'spaceId',
      'x',
      'y',
      'z',
    }).isNotEmpty) {
      return err(FailureCode.invalidArgument, 'bad waypoint fields');
    }
    final id = node['id'];
    final spaceId = node['spaceId'];
    final x = node['x'];
    final y = node['y'];
    final z = node['z'];
    if (id is! String ||
        !_expectedNodeId(id, residentId, hostOwnerId) ||
        spaceId is! String ||
        x is! num ||
        y is! num ||
        z is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !z.isFinite) {
      return err(FailureCode.invalidArgument, 'bad waypoint');
    }
    if (!_expectedNodeSpace(id, spaceId, residentId, hostOwnerId)) {
      return err(FailureCode.invalidArgument, 'waypoint space mismatch');
    }
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad waypoint space');
    }
    nodes.add(
      Waypoint(
        id: id,
        spaceId: spaceId,
        x: x.toDouble(),
        y: y.toDouble(),
        z: z.toDouble(),
      ),
    );
  }
  final edges = <WaypointEdge>[];
  for (final entry in rawEdges) {
    if (entry is! Map || entry.keys.any((key) => key is! String)) {
      return err(FailureCode.invalidArgument, 'bad edge');
    }
    final edge = entry.cast<String, Object?>();
    if (edge.keys.toSet().difference(const {
      'from',
      'to',
      'bidirectional',
    }).isNotEmpty) {
      return err(FailureCode.invalidArgument, 'bad edge fields');
    }
    final from = edge['from'];
    final to = edge['to'];
    final bidirectional = edge['bidirectional'];
    if (from is! String ||
        to is! String ||
        (bidirectional != null && bidirectional is! bool)) {
      return err(FailureCode.invalidArgument, 'bad edge');
    }
    edges.add(
      WaypointEdge(from, to, bidirectional: bidirectional as bool? ?? true),
    );
  }
  final built = WaypointGraph.build(nodes: nodes, edges: edges);
  if (built.isErr) return built;
  final destination = location == VisitLocation.indoor
      ? 'door:$hostOwnerId'
      : 'yard:$hostOwnerId';
  if (built.value.node('home:$residentId') == null ||
      built.value.node(destination) == null) {
    return err(FailureCode.invalidArgument, 'journey endpoints missing');
  }
  return built;
}

bool _expectedNodeId(String id, String residentId, String hostOwnerId) {
  if (id.length > 64) return false;
  final endpoints = <String>{
    'home:$residentId',
    'gate:$residentId',
    'home:$hostOwnerId',
    'gate:$hostOwnerId',
    'yard:$hostOwnerId',
    'door:$hostOwnerId',
  };
  if (endpoints.contains(id)) return true;
  return RegExp(
    r'^street(?:$|(?::[A-Za-z0-9_-]+)$|(?:-[A-Za-z0-9_-]+)(?::[A-Za-z0-9_-]+)?$)',
  ).hasMatch(id);
}

bool _expectedNodeSpace(
  String id,
  String spaceId,
  String residentId,
  String hostOwnerId,
) {
  final isStreet = RegExp(
    r'^street(?:$|(?::[A-Za-z0-9_-]+)$|(?:-[A-Za-z0-9_-]+)(?::[A-Za-z0-9_-]+)?$)',
  ).hasMatch(id);
  if (isStreet) return spaceId == 'street';
  if (id == 'home:$residentId' || id == 'gate:$residentId') {
    return spaceId == residentId;
  }
  return spaceId == hostOwnerId;
}

/// Presence may cross the host's gate before admission. The yard is allowed for
/// a yard arrival or as the approach to an invited door, but home/door may only
/// be the final destination of their authorized journey type. A self-ID start
/// remains valid long enough for the ordinary policy to reject a self-visit.
bool _validJourneyPath(
  List<Waypoint> path,
  String residentId,
  String hostOwnerId,
  VisitLocation location,
) {
  for (var i = 0; i < path.length; i++) {
    final waypoint = path[i];
    if (waypoint.spaceId != hostOwnerId) continue;
    if (i == 0 &&
        residentId == hostOwnerId &&
        waypoint.id == 'home:$residentId') {
      continue;
    }
    if (waypoint.id == 'gate:$hostOwnerId') continue;
    final isDestination = i == path.length - 1;
    if (waypoint.id == 'yard:$hostOwnerId' &&
        (location == VisitLocation.indoor || isDestination)) {
      continue;
    }
    if (waypoint.id == 'door:$hostOwnerId' &&
        location == VisitLocation.indoor &&
        isDestination) {
      continue;
    }
    return false;
  }
  return true;
}

List<Waypoint>? _waypoints(WaypointGraph graph, List<String> ids) {
  final result = <Waypoint>[];
  for (final id in ids) {
    final node = graph.node(id);
    if (node == null) return null;
    result.add(node);
  }
  return List<Waypoint>.unmodifiable(result);
}

bool _isGateHandoff(Waypoint from, Waypoint to) {
  if (from.spaceId == to.spaceId) return false;
  final gate = from.id.startsWith('gate:') ? from : null;
  final streetGate = to.id.startsWith('street-gate:') ? to : null;
  if (gate == null || streetGate == null) {
    final reverseGate = to.id.startsWith('gate:') ? to : null;
    final reverseStreetGate = from.id.startsWith('street-gate:') ? from : null;
    if (reverseGate == null || reverseStreetGate == null) return false;
    return _matchingGates(reverseGate, reverseStreetGate);
  }
  return _matchingGates(gate, streetGate);
}

bool _matchingGates(Waypoint gate, Waypoint streetGate) =>
    gate.id == 'gate:${gate.spaceId}' &&
    streetGate.spaceId == 'street' &&
    streetGate.id == 'street-gate:${gate.spaceId}';

double _segmentLength(Waypoint from, Waypoint to) {
  // Matching gate names denote the same physical point in two frames. Other
  // legacy cross-space edges keep their timing, but _sample never mixes them.
  if (_isGateHandoff(from, to)) return 0;
  return from.distanceTo(to);
}

double _pathDistance(List<Waypoint> path) {
  var total = 0.0;
  for (var i = 1; i < path.length; i++) {
    total += _segmentLength(path[i - 1], path[i]);
  }
  return total;
}

({Waypoint waypoint, double x, double y, double z}) _sample(
  List<Waypoint> path,
  double distance,
) {
  if (path.length == 1 || distance <= 0) {
    final point = path.first;
    return (waypoint: point, x: point.x, y: point.y, z: point.z);
  }
  var traversed = 0.0;
  for (var i = 1; i < path.length; i++) {
    final from = path[i - 1];
    final to = path[i];
    final length = _segmentLength(from, to);
    if (length == 0) continue;
    if (distance <= traversed + length + 1e-9) {
      final fraction = ((distance - traversed) / length).clamp(0.0, 1.0);
      final point = fraction >= 1 ? to : from;
      if (from.spaceId != to.spaceId) {
        // A gate handoff is one physical point expressed in two frames. Never
        // numerically interpolate those coordinates; the renderer converts
        // each endpoint to the common street frame and sees no excursion.
        return (waypoint: point, x: point.x, y: point.y, z: point.z);
      }
      return (
        waypoint: point,
        x: from.x + (to.x - from.x) * fraction,
        y: from.y + (to.y - from.y) * fraction,
        z: from.z + (to.z - from.z) * fraction,
      );
    }
    traversed += length;
  }
  final point = path.last;
  return (waypoint: point, x: point.x, y: point.y, z: point.z);
}
