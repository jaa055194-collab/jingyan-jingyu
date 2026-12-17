/// FR-36/FR-37 presence 的 SQLite 实现。与 `InMemoryPresenceService` 共用同一组契约测试。
///
/// 位置权威、拜访会话、门锁与日志都落库；`_online` 是宿主进程级状态（离线冻结）。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'database_visit_access_policy.dart';
import 'presence.dart';

class SqlitePresenceService implements PresenceService, AiLifePresenceWriter {
  SqlitePresenceService({
    required this.database,
    this.clock = const SystemClock(),
    VisitAccessPolicy? policy,
  }) : _policy = policy ?? DatabaseVisitAccessPolicy(database: database);

  final Database database;
  final Clock clock;
  final VisitAccessPolicy _policy;

  bool _online = true;
  DateTime? _frozenSince;
  int _seq = 0;
  bool? _hasLifePresenceTable;

  @override
  Duration get syncInterval => const Duration(milliseconds: 250);

  @override
  bool get isOnline => _online;

  @override
  DateTime? get frozenSince => _frozenSince;

  @override
  Future<void> setOnline(bool online) async {
    if (_online == online) return;
    _online = online;
    _frozenSince = online ? null : clock.now().toUtc();
  }

  static VisitLocation _location(Object? raw) =>
      raw == VisitLocation.indoor.wire
      ? VisitLocation.indoor
      : VisitLocation.yard;

  static VisitStatus _status(Object? raw) => switch (raw) {
    'ended' => VisitStatus.ended,
    'timed_out' => VisitStatus.timedOut,
    'denied' => VisitStatus.denied,
    _ => VisitStatus.active,
  };

  PresenceRecord? _toRecord(Map<String, Object?> row) {
    try {
      final rawLocation = row['location'];
      final rawCell = row['cell_id'];
      final rawYaw = row['yaw'];
      return PresenceRecord(
        residentId: row['resident_id'] as String,
        spaceId: row['space_id'] as String,
        position: Position(
          (row['x'] as num).toDouble(),
          (row['y'] as num).toDouble(),
          (row['z'] as num).toDouble(),
        ),
        motion:
            PresenceMotion.tryParse(row['motion'] as String) ??
            PresenceMotion.idle,
        updatedAt: DateTime.parse(row['updated_at'] as String),
        location: rawLocation == VisitLocation.indoor.wire
            ? VisitLocation.indoor
            : rawLocation == VisitLocation.yard.wire
            ? VisitLocation.yard
            : null,
        cellId: rawCell is String && rawCell.isNotEmpty ? rawCell : null,
        yaw: rawYaw is num && rawYaw.isFinite ? rawYaw.toDouble() : null,
      );
    } catch (_) {
      return null;
    }
  }

  PresenceRecord _decorate(
    PresenceRecord record,
    Map<String, ({String? label, String? status})> meta,
  ) {
    final value = meta[record.residentId];
    if (value == null) return record;
    return PresenceRecord(
      residentId: record.residentId,
      spaceId: record.spaceId,
      position: record.position,
      motion: record.motion,
      updatedAt: record.updatedAt,
      label: value.label,
      status: value.status,
      location: record.location,
      cellId: record.cellId,
      yaw: record.yaw,
    );
  }

  /// Life labels live in the life-owned `life_presence` table; it may not exist
  /// in installations that only run the world tests, so probe once and fall back
  /// to plain presence records without mutating world semantics.
  Future<Map<String, ({String? label, String? status})>> _lifeMeta() async {
    final present =
        _hasLifePresenceTable ??
        (await database.query(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='life_presence'",
        )).isNotEmpty;
    _hasLifePresenceTable = present;
    if (!present) return const <String, ({String? label, String? status})>{};
    final rows = await database.query(
      'SELECT ai_account_id,status_label FROM life_presence',
    );
    final result = <String, ({String? label, String? status})>{};
    for (final row in rows) {
      final resident = row['ai_account_id'];
      final raw = row['status_label'];
      if (resident is! String || raw is! String) continue;
      String? label = raw;
      String? status;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          label = decoded['label'] as String?;
          final presence = decoded['presence'] as String?;
          status = switch (presence) {
            'available' => 'online',
            'busy' => 'busy',
            'away' => 'away',
            'offline' => 'offline',
            _ => null,
          };
        }
      } catch (_) {
        // Bare legacy label.
      }
      result[resident] = (label: label, status: status);
    }
    return result;
  }

  @override
  Future<Result<PresenceRecord>> upsertAiPresence({
    required String aiAccountId,
    required String homeSpaceId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    required String label,
    required String status,
  }) async {
    try {
      validateId(aiAccountId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (!position.x.isFinite || !position.y.isFinite || !position.z.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite position');
    }
    if (label.isEmpty || label.runes.length > 32 || !_validLifeStatus(status)) {
      return err(FailureCode.invalidArgument, 'bad life presence label');
    }
    final now = clock.now().toUtc();
    await database.execute(
      '''INSERT INTO world_presence
(resident_id,space_id,home_space_id,x,y,z,motion,updated_at)
VALUES(?,?,?,?,?,?,?,?)
ON CONFLICT(resident_id) DO UPDATE SET
space_id=excluded.space_id,home_space_id=excluded.home_space_id,
x=excluded.x,y=excluded.y,z=excluded.z,motion=excluded.motion,updated_at=excluded.updated_at''',
      [
        aiAccountId,
        spaceId,
        homeSpaceId,
        position.x,
        position.y,
        position.z,
        motion.wire,
        now.toIso8601String(),
      ],
    );
    // The upsert leaves the v2.1 walk columns untouched; read the row once so
    // the returned snapshot carries the preserved location/cellId/yaw.
    final stored = (await record(aiAccountId)).valueOrNull;
    return Ok(
      PresenceRecord(
        residentId: aiAccountId,
        spaceId: spaceId,
        position: position,
        motion: motion,
        updatedAt: now,
        label: label,
        status: status,
        location: stored?.location,
        cellId: stored?.cellId,
        yaw: stored?.yaw,
      ),
    );
  }

  VisitSession? _toVisit(Map<String, Object?> row) {
    try {
      final endedRaw = row['ended_at'];
      return VisitSession(
        visitId: row['visit_id'] as String,
        visitorId: row['visitor_id'] as String,
        hostOwnerId: row['host_owner_id'] as String,
        location: _location(row['location']),
        status: _status(row['status']),
        startedAt: DateTime.parse(row['started_at'] as String),
        endedAt: endedRaw is String ? DateTime.parse(endedRaw) : null,
      );
    } catch (_) {
      return null;
    }
  }

  PresenceEvent? _toEvent(Map<String, Object?> row) {
    try {
      final rawDetails = row['details'];
      final decoded = rawDetails is String ? jsonDecode(rawDetails) : null;
      return PresenceEvent(
        action: row['action'] as String,
        visitorId: row['visitor_id'] as String?,
        hostOwnerId: row['host_owner_id'] as String?,
        visitId: row['visit_id'] as String?,
        at: DateTime.parse(row['at'] as String),
        details: decoded is Map<String, dynamic>
            ? Map<String, Object?>.unmodifiable(decoded.cast<String, Object?>())
            : const <String, Object?>{},
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _log(
    String action,
    String? visitorId,
    String? hostOwnerId,
    String? visitId, {
    Map<String, Object?> details = const <String, Object?>{},
  }) async {
    await database.execute(
      'INSERT INTO world_presence_events('
      'action, visitor_id, host_owner_id, visit_id, at, details'
      ') VALUES(?,?,?,?,?,?)',
      [
        action,
        visitorId,
        hostOwnerId,
        visitId,
        clock.now().toUtc().toIso8601String(),
        jsonEncode(details),
      ],
    );
  }

  @override
  Future<Result<void>> registerResident({
    required String residentId,
    required String homeSpaceId,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final now = clock.now().toUtc();
    await database.execute(
      'INSERT INTO world_presence('
      'resident_id, space_id, home_space_id, x, y, z, motion, updated_at'
      ') VALUES(?,?,?,0,0,0,?,?) '
      'ON CONFLICT(resident_id) DO UPDATE SET '
      'home_space_id=excluded.home_space_id',
      [
        residentId,
        homeSpaceId,
        homeSpaceId,
        PresenceMotion.idle.wire,
        now.toIso8601String(),
      ],
    );
    return const Ok<void>(null);
  }

  @override
  Future<String?> homeSpaceOf(String residentId) async {
    final rows = await database.query(
      'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
      [residentId],
    );
    if (rows.isEmpty) return null;
    return rows.single['home_space_id'] as String?;
  }

  @override
  Future<Result<PresenceRecord>> move({
    required String residentId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    VisitLocation? location,
    String? cellId,
    double? yaw,
  }) async {
    if (!_online) {
      return err(FailureCode.unavailable, 'host offline: position frozen');
    }
    try {
      validateId(residentId, kind: 'resident');
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (!position.x.isFinite || !position.y.isFinite || !position.z.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite position');
    }
    if (yaw != null && !yaw.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite yaw');
    }
    final rows = await database.query(
      'SELECT location, cell_id, yaw FROM world_presence WHERE resident_id = ?',
      [residentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'resident not found');
    final previous = rows.single;
    final nextLocation = location ?? _locationOrNull(previous['location']);
    final nextCell = cellId ?? (previous['cell_id'] as String?);
    final rawYaw = previous['yaw'];
    final nextYaw = yaw ?? (rawYaw is num && rawYaw.isFinite
        ? rawYaw.toDouble()
        : null);
    final now = clock.now().toUtc();
    await database.execute(
      'UPDATE world_presence SET space_id=?, x=?, y=?, z=?, motion=?, '
      'location=?, cell_id=?, yaw=?, updated_at=? WHERE resident_id=?',
      [
        spaceId,
        position.x,
        position.y,
        position.z,
        motion.wire,
        nextLocation?.wire,
        nextCell,
        nextYaw,
        now.toIso8601String(),
        residentId,
      ],
    );
    return Ok(
      PresenceRecord(
        residentId: residentId,
        spaceId: spaceId,
        position: position,
        motion: motion,
        updatedAt: now,
        location: nextLocation,
        cellId: nextCell,
        yaw: nextYaw,
      ),
    );
  }

  /// 门禁后的位置快照；见 `filterVisiblePresence` 的可见性规则。
  @override
  Future<Result<List<PresenceRecord>>> visiblePositions({
    required String viewerId,
    required String spaceId,
  }) async {
    final all = await positions(spaceId);
    if (all.isErr) return Err(all.failureOrNull!);
    final visible = await filterVisiblePresence(
      policy: _policy,
      viewerId: viewerId,
      spaceId: spaceId,
      records: all.value,
      viewerVisit: await activeVisitInSpace(
        visitorId: viewerId,
        spaceId: spaceId,
      ),
      isOwner:
          spaceId == viewerId ||
          await homeSpaceOf(viewerId) == spaceId,
    );
    return Ok(visible);
  }

  @override
  Future<VisitSession?> activeVisitInSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    final rows = await database.query(
      "SELECT * FROM world_visits WHERE visitor_id = ? AND status = 'active' "
      'ORDER BY started_at',
      [visitorId],
    );
    for (final row in rows) {
      final visit = _toVisit(row);
      if (visit == null) continue;
      final hostRows = await database.query(
        'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
        [visit.hostOwnerId],
      );
      final hostSpace = hostRows.isEmpty
          ? visit.hostOwnerId
          : hostRows.single['home_space_id'] as String;
      if (hostSpace == spaceId) return visit;
    }
    return null;
  }

  static VisitLocation? _locationOrNull(Object? raw) =>
      raw == VisitLocation.indoor.wire
      ? VisitLocation.indoor
      : raw == VisitLocation.yard.wire
      ? VisitLocation.yard
      : null;

  @override
  Future<Result<List<PresenceRecord>>> positions(String spaceId) async {
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    final rows = await database.query(
      'SELECT * FROM world_presence WHERE space_id = ? ORDER BY resident_id',
      [spaceId],
    );
    final meta = await _lifeMeta();
    final records = <PresenceRecord>[];
    for (final row in rows) {
      final record = _toRecord(row);
      if (record == null) {
        return err(FailureCode.internal, 'corrupt presence row');
      }
      records.add(_decorate(record, meta));
    }
    return Ok(List<PresenceRecord>.unmodifiable(records));
  }

  @override
  Future<Result<PresenceRecord>> record(String residentId) async {
    final rows = await database.query(
      'SELECT * FROM world_presence WHERE resident_id = ?',
      [residentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'resident not found');
    final record = _toRecord(rows.single);
    if (record == null) {
      return err(FailureCode.internal, 'corrupt presence row');
    }
    return Ok(_decorate(record, await _lifeMeta()));
  }

  @override
  Future<Result<VisitSession>> getVisit(String visitId) async {
    final rows = await database.query(
      'SELECT * FROM world_visits WHERE visit_id = ?',
      [visitId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'visit not found');
    final visit = _toVisit(rows.single);
    if (visit == null) return err(FailureCode.internal, 'corrupt visit row');
    return Ok(visit);
  }

  @override
  Future<Result<String>> grantInvitation({
    required String hostOwnerId,
    required String visitorId,
  }) async {
    try {
      validateId(hostOwnerId, kind: 'owner');
      validateId(visitorId, kind: 'visitor');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final now = clock.now().toUtc();
    final token = 'inv_${now.microsecondsSinceEpoch}_${++_seq}';
    await database.execute(
      'INSERT INTO world_invitations(token, visitor_id, host_owner_id, created_at) '
      'VALUES(?,?,?,?)',
      [token, visitorId, hostOwnerId, now.toIso8601String()],
    );
    return Ok(token);
  }

  @override
  Future<Result<int>> revokeInvitations({
    required String hostOwnerId,
    required String visitorId,
  }) async {
    try {
      validateId(hostOwnerId, kind: 'owner');
      validateId(visitorId, kind: 'visitor');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final rows = await database.query(
      'SELECT COUNT(*) AS c FROM world_invitations '
      'WHERE host_owner_id = ? AND visitor_id = ?',
      [hostOwnerId, visitorId],
    );
    final removed = rows.single['c'] as int;
    if (removed == 0) return const Ok<int>(0);
    await database.execute(
      'DELETE FROM world_invitations WHERE host_owner_id = ? AND visitor_id = ?',
      [hostOwnerId, visitorId],
    );
    await _log(
      PresenceEventAction.invitationRevoked,
      visitorId,
      hostOwnerId,
      null,
      details: <String, Object?>{'count': removed},
    );
    return Ok(removed);
  }

  @override
  Future<Result<VisitSession>> requestVisit({
    required String visitorId,
    required String hostOwnerId,
    required VisitLocation location,
    String? invitationToken,
  }) async {
    if (!_online) return err(FailureCode.unavailable, 'host offline');
    try {
      validateId(visitorId, kind: 'visitor');
      validateId(hostOwnerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final visitorRows = await database.query(
      'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
      [visitorId],
    );
    if (visitorRows.isEmpty) {
      return err(FailureCode.notFound, 'visitor not registered');
    }
    if (await _policy.isBlocked(visitorId, hostOwnerId)) {
      await _log(
        PresenceEventAction.visitBlocked,
        visitorId,
        hostOwnerId,
        null,
      );
      return err(FailureCode.forbidden, 'blocked');
    }
    if (!await _policy.areFriends(visitorId, hostOwnerId)) {
      await _log(
        PresenceEventAction.visitNotFriend,
        visitorId,
        hostOwnerId,
        null,
      );
      return err(FailureCode.forbidden, 'not friends');
    }
    final countRows = await database.query(
      "SELECT COUNT(*) AS c FROM world_visits "
      "WHERE host_owner_id = ? AND status = 'active'",
      [hostOwnerId],
    );
    final activeCount = countRows.single['c'] as int;
    if (activeCount >= maxVisitorsPerHost) {
      await _log(
        PresenceEventAction.visitCapacityRejected,
        visitorId,
        hostOwnerId,
        null,
      );
      return err(FailureCode.conflict, 'visit capacity reached');
    }
    if (location == VisitLocation.indoor) {
      final invitation = invitationToken == null
          ? const <Map<String, Object?>>[]
          : await database.query(
              'SELECT visitor_id, host_owner_id FROM world_invitations WHERE token = ?',
              [invitationToken],
            );
      final valid =
          invitation.isNotEmpty &&
          invitation.single['visitor_id'] == visitorId &&
          invitation.single['host_owner_id'] == hostOwnerId;
      if (!valid) {
        await _log(
          PresenceEventAction.visitDoorLocked,
          visitorId,
          hostOwnerId,
          null,
        );
        return err(FailureCode.forbidden, 'indoor requires invitation');
      }
      if (!await _policy.isHostPresent(hostOwnerId)) {
        if (!await _policy.aiReceivesWhileAbsent(hostOwnerId)) {
          await _log(
            PresenceEventAction.visitHostAbsent,
            visitorId,
            hostOwnerId,
            null,
          );
          return err(FailureCode.unavailable, 'host absent');
        }
      }
    }
    final now = clock.now().toUtc();
    final visitId = 'visit_${now.microsecondsSinceEpoch}_${++_seq}';
    final hostRows = await database.query(
      'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
      [hostOwnerId],
    );
    final hostSpace = hostRows.isEmpty
        ? hostOwnerId
        : hostRows.single['home_space_id'] as String;
    await database.execute(
      'UPDATE world_presence SET space_id=?, motion=?, location=?, cell_id=NULL, '
      'updated_at=? WHERE resident_id=?',
      [
        hostSpace,
        PresenceMotion.idle.wire,
        location.wire,
        now.toIso8601String(),
        visitorId,
      ],
    );
    await database.execute(
      'INSERT INTO world_visits('
      'visit_id, visitor_id, host_owner_id, location, status, started_at, ended_at'
      ') VALUES(?,?,?,?,?,?,NULL)',
      [
        visitId,
        visitorId,
        hostOwnerId,
        location.wire,
        VisitStatus.active.wire,
        now.toIso8601String(),
      ],
    );
    await _log(
      PresenceEventAction.visitStarted,
      visitorId,
      hostOwnerId,
      visitId,
    );
    return Ok(
      VisitSession(
        visitId: visitId,
        visitorId: visitorId,
        hostOwnerId: hostOwnerId,
        location: location,
        status: VisitStatus.active,
        startedAt: now,
        endedAt: null,
      ),
    );
  }

  @override
  Future<List<VisitSession>> activeVisits(String hostOwnerId) async {
    final rows = await database.query(
      "SELECT * FROM world_visits WHERE host_owner_id = ? AND status = 'active' "
      'ORDER BY started_at',
      [hostOwnerId],
    );
    final visits = <VisitSession>[];
    for (final row in rows) {
      final visit = _toVisit(row);
      if (visit != null) visits.add(visit);
    }
    return List<VisitSession>.unmodifiable(visits);
  }

  @override
  Future<Result<VisitSession>> endVisit(String visitId) =>
      _finish(visitId, VisitStatus.ended, PresenceEventAction.visitEnded);

  @override
  Future<Result<VisitSession>> timeoutVisit(String visitId) => _finish(
    visitId,
    VisitStatus.timedOut,
    PresenceEventAction.visitTimeoutHome,
  );

  Future<Result<VisitSession>> _finish(
    String visitId,
    VisitStatus status,
    String action,
  ) async {
    final rows = await database.query(
      'SELECT * FROM world_visits WHERE visit_id = ?',
      [visitId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'visit not found');
    final visit = _toVisit(rows.single);
    if (visit == null) return err(FailureCode.internal, 'corrupt visit row');
    if (!visit.isActive) return err(FailureCode.conflict, 'visit not active');
    final now = clock.now().toUtc();
    await database.execute(
      'UPDATE world_visits SET status=?, ended_at=? WHERE visit_id=?',
      [status.wire, now.toIso8601String(), visitId],
    );
    final homeRows = await database.query(
      'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
      [visit.visitorId],
    );
    if (homeRows.isNotEmpty) {
      await database.execute(
        'UPDATE world_presence SET space_id=?, motion=?, location=NULL, '
        'cell_id=NULL, updated_at=? WHERE resident_id=?',
        [
          homeRows.single['home_space_id'],
          PresenceMotion.idle.wire,
          now.toIso8601String(),
          visit.visitorId,
        ],
      );
    }
    await _log(action, visit.visitorId, visit.hostOwnerId, visit.visitId);
    return Ok(
      VisitSession(
        visitId: visit.visitId,
        visitorId: visit.visitorId,
        hostOwnerId: visit.hostOwnerId,
        location: visit.location,
        status: status,
        startedAt: visit.startedAt,
        endedAt: now,
      ),
    );
  }

  @override
  Future<void> recordJourneyTimeout({
    required String residentId,
    required String hostOwnerId,
  }) async {
    await _log(
      PresenceEventAction.visitTimeoutHome,
      residentId,
      hostOwnerId,
      null,
    );
  }

  @override
  Future<void> recordWalkDenied({
    required String residentId,
    required String spaceId,
    required String reason,
  }) async {
    await _log(
      PresenceEventAction.walkDenied,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{'reason': reason},
    );
  }

  @override
  Future<void> recordDoorChanged({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String state,
    required int revision,
  }) async {
    await _log(
      PresenceEventAction.doorChanged,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{
        'doorId': doorId,
        'state': state,
        'revision': revision,
      },
    );
  }

  @override
  Future<void> recordDoorDenied({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String reason,
  }) async {
    await _log(
      PresenceEventAction.doorDenied,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{'doorId': doorId, 'reason': reason},
    );
  }

  @override
  Future<Result<void>> clearIndoor({required String residentId}) async {
    final rows = await database.query(
      'SELECT 1 FROM world_presence WHERE resident_id = ?',
      [residentId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'resident not found');
    }
    await database.execute(
      // location/cell_id 显式清空；yaw/位置/动作/生活标签保留（非室内维度）。
      'UPDATE world_presence SET location=NULL, cell_id=NULL, updated_at=? '
      'WHERE resident_id=?',
      [clock.now().toUtc().toIso8601String(), residentId],
    );
    return const Ok<void>(null);
  }

  @override
  Future<List<PresenceEvent>> events({String? hostOwnerId}) async {
    final rows = hostOwnerId == null
        ? await database.query(
            'SELECT * FROM world_presence_events ORDER BY id',
          )
        : await database.query(
            'SELECT * FROM world_presence_events WHERE host_owner_id = ? ORDER BY id',
            [hostOwnerId],
          );
    final events = <PresenceEvent>[];
    for (final row in rows) {
      final event = _toEvent(row);
      if (event != null) events.add(event);
    }
    return List<PresenceEvent>.unmodifiable(events);
  }
}

bool _validLifeStatus(String status) =>
    status == 'online' ||
    status == 'busy' ||
    status == 'away' ||
    status == 'offline';
