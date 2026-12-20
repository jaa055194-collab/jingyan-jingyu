/// FR-36/FR-37 presence 的 SQLite 实现。与 `InMemoryPresenceService` 共用同一组契约测试。
///
/// 位置权威、拜访会话、门锁与日志都落库；`_online` 是宿主进程级状态（离线冻结）。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'database_visit_access_policy.dart';
import 'presence.dart';

class SqlitePresenceService implements PresenceService, AiLifePresenceWriter {
  SqlitePresenceService({
    required this.database,
    this.clock = const SystemClock(),
    VisitAccessPolicy? policy,
    this.invitationTtl = const Duration(hours: 24),
    this.visitTtl = const Duration(hours: 2),
  }) : _policy = policy ?? DatabaseVisitAccessPolicy(database: database, clock: clock);

  final Database database;
  final Clock clock;
  final VisitAccessPolicy _policy;

  /// R3/W5：室内邀请有效期（默认 24h）与拜访有效期（默认 2h）。
  final Duration invitationTtl;
  final Duration visitTtl;

  bool _online = true;
  DateTime? _frozenSince;
  int _seq = 0;
  static final Random _tokenRandom = Random.secure();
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

  static DateTime? _timeOrNull(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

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
      final expiresRaw = row['expires_at'];
      final endedReason = row['ended_reason'];
      return VisitSession(
        visitId: row['visit_id'] as String,
        visitorId: row['visitor_id'] as String,
        hostOwnerId: row['host_owner_id'] as String,
        location: _location(row['location']),
        status: _status(row['status']),
        startedAt: DateTime.parse(row['started_at'] as String),
        endedAt: endedRaw is String ? DateTime.parse(endedRaw) : null,
        expiresAt: expiresRaw is String ? DateTime.tryParse(expiresRaw) : null,
        endedReason: endedReason is String && endedReason.isNotEmpty
            ? endedReason
            : null,
        pausedAt: _timeOrNull(row['paused_at']),
        pausedUntil: _timeOrNull(row['paused_until']),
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
      'AND paused_until IS NULL ORDER BY started_at',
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
    // 跨重启唯一：时间戳 + 进程内序号 + 随机后缀（同毫秒/同一 FakeClock 重开不撞 PK）。
    final token =
        'inv_${now.microsecondsSinceEpoch}_${++_seq}_${_tokenRandom.nextInt(1 << 32).toRadixString(16)}';
    await database.execute(
      'INSERT INTO world_invitations(token, visitor_id, host_owner_id, created_at, '
      'expires_at) VALUES(?,?,?,?,?)',
      [
        token,
        visitorId,
        hostOwnerId,
        now.toIso8601String(),
        now.add(invitationTtl).toIso8601String(),
      ],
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
    final now = clock.now().toUtc();
    final removed = await database.execute(
      'UPDATE world_invitations SET revoked_at = ? '
      'WHERE host_owner_id = ? AND visitor_id = ? '
      'AND revoked_at IS NULL',
      [now.toIso8601String(), hostOwnerId, visitorId],
    );
    if (removed == 0) return const Ok<int>(0);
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
    // 策略读取必须在事务外（事务内不可调用外层 Database）；结果作为准入输入。
    final hostPresent = await _policy.isHostPresent(hostOwnerId);
    final receptionAllowed =
        hostPresent || await _policy.aiReceivesWhileAbsent(hostOwnerId);

    final result = await database.transaction<Result<VisitSession>>((tx) async {
      final now = clock.now().toUtc();
      final nowIso = now.toIso8601String();
      final hostSpaceRows = await tx.query(
        'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
        [hostOwnerId],
      );
      final hostSpace = hostSpaceRows.isEmpty
          ? hostOwnerId
          : hostSpaceRows.single['home_space_id'] as String;

      Future<String?> invitationFailure(String? token) async {
        if (token == null) return 'indoor requires invitation';
        final rows = await tx.query(
          'SELECT visitor_id, host_owner_id, expires_at, consumed_at, revoked_at '
          'FROM world_invitations WHERE token = ?',
          [token],
        );
        if (rows.isEmpty) return 'indoor requires invitation';
        final row = rows.single;
        if (row['visitor_id'] != visitorId ||
            row['host_owner_id'] != hostOwnerId) {
          return 'indoor requires invitation';
        }
        if (row['consumed_at'] != null) return 'invitation_used';
        if (row['revoked_at'] != null) return 'invitation_revoked';
        final exp = _timeOrNull(row['expires_at']);
        if (exp != null && !exp.isAfter(now)) return 'invitation_expired';
        return null;
      }

      Future<void> audit(
        String action,
        String? visitId, {
        Map<String, Object?> details = const <String, Object?>{},
      }) async {
        await tx.execute(
          'INSERT INTO world_presence_events('
          'action, visitor_id, host_owner_id, visit_id, at, details'
          ') VALUES(?,?,?,?,?,?)',
          [
            action,
            visitorId,
            hostOwnerId,
            visitId,
            nowIso,
            jsonEncode(details),
          ],
        );
      }

      // R3/W5：同一访客已有 active 拜访（含暂停/重连窗）时不重复占名额。
      final existingRows = await tx.query(
        "SELECT * FROM world_visits WHERE visitor_id = ? "
        "AND host_owner_id = ? AND status = 'active' ORDER BY started_at LIMIT 1",
        [visitorId, hostOwnerId],
      );
      var existing = existingRows.isEmpty ? null : existingRows.single;
      if (existing != null) {
        final pausedUntil = _timeOrNull(existing['paused_until']);
        if (pausedUntil != null && !pausedUntil.isAfter(now)) {
          // 重连窗已过：结算 timed_out，再走全新准入。
          await tx.execute(
            "UPDATE world_visits SET status='timed_out', ended_at=?, "
            "ended_reason='disconnect_timeout', paused_at=NULL, paused_until=NULL "
            'WHERE visit_id=?',
            [nowIso, existing['visit_id']],
          );
          await audit(
            PresenceEventAction.visitTimeoutHome,
            existing['visit_id'] as String?,
            details: <String, Object?>{'reason': 'disconnect_timeout'},
          );
          existing = null;
        } else if (pausedUntil != null) {
          // 重连窗内：恢复原会话（可原位升级 yard→indoor），不额外占名额。
          final existingLocation = _location(existing['location']);
          var targetLocation = existingLocation;
          String? newToken;
          if (location == VisitLocation.indoor) {
            if (existingLocation == VisitLocation.indoor) {
              final bound = existing['invitation_token'];
              final invRows = bound is String
                  ? await tx.query(
                      'SELECT expires_at, revoked_at FROM world_invitations '
                      'WHERE token = ?',
                      [bound],
                    )
                  : const <Map<String, Object?>>[];
              final inv = invRows.isEmpty ? null : invRows.single;
              final exp = inv == null ? null : _timeOrNull(inv['expires_at']);
              if (inv == null ||
                  inv['revoked_at'] != null ||
                  (exp != null && !exp.isAfter(now))) {
                return err(FailureCode.forbidden, 'invitation_revoked');
              }
            } else {
              final failure = await invitationFailure(invitationToken);
              if (failure != null) {
                return err(FailureCode.forbidden, failure);
              }
            }
            if (!receptionAllowed) {
              return err(FailureCode.unavailable, 'host absent');
            }
          }
          if (location == VisitLocation.indoor &&
              existingLocation != VisitLocation.indoor) {
            final consumed = await tx.execute(
              'UPDATE world_invitations SET consumed_at = ? '
              'WHERE token = ? AND consumed_at IS NULL AND revoked_at IS NULL',
              [nowIso, invitationToken],
            );
            if (consumed == 0) {
              return err(FailureCode.forbidden, 'invitation_used');
            }
            newToken = invitationToken;
            targetLocation = VisitLocation.indoor;
          }
          await tx.execute(
            'UPDATE world_visits SET location=?, paused_at=NULL, paused_until=NULL, '
            'last_seen_at=?, invitation_token=COALESCE(?, invitation_token) '
            'WHERE visit_id=?',
            [targetLocation.wire, nowIso, newToken, existing['visit_id']],
          );
          await tx.execute(
            'UPDATE world_presence SET space_id=?, x=?, y=?, z=?, motion=?, '
            'location=?, cell_id=?, yaw=?, updated_at=? WHERE resident_id=?',
            [
              hostSpace,
              existing['paused_x'],
              existing['paused_y'],
              existing['paused_z'],
              PresenceMotion.idle.wire,
              targetLocation.wire,
              existing['paused_cell_id'],
              existing['paused_yaw'],
              nowIso,
              visitorId,
            ],
          );
          await audit(
            PresenceEventAction.visitResumed,
            existing['visit_id'] as String?,
          );
          final rows = await tx.query(
            'SELECT * FROM world_visits WHERE visit_id = ?',
            [existing['visit_id']],
          );
          return Ok<VisitSession>(_toVisit(rows.single)!);
        } else {
          final existingLocation = _location(existing['location']);
          if (existingLocation == location) {
            return Ok<VisitSession>(_toVisit(existing)!);
          }
          if (existingLocation == VisitLocation.yard &&
              location == VisitLocation.indoor) {
            final failure = await invitationFailure(invitationToken);
            if (failure != null) {
              return err(FailureCode.forbidden, failure);
            }
            if (!receptionAllowed) {
              return err(FailureCode.unavailable, 'host absent');
            }
            final consumed = await tx.execute(
              'UPDATE world_invitations SET consumed_at = ? '
              'WHERE token = ? AND consumed_at IS NULL AND revoked_at IS NULL',
              [nowIso, invitationToken],
            );
            if (consumed == 0) {
              return err(FailureCode.forbidden, 'invitation_used');
            }
            await tx.execute(
              "UPDATE world_visits SET location='indoor', invitation_token=?, "
              'last_seen_at=? WHERE visit_id=?',
              [invitationToken, nowIso, existing['visit_id']],
            );
            await tx.execute(
              "UPDATE world_presence SET space_id=?, location='indoor', "
              "cell_id=NULL, motion='idle', updated_at=? WHERE resident_id=?",
              [hostSpace, nowIso, visitorId],
            );
            final rows = await tx.query(
              'SELECT * FROM world_visits WHERE visit_id = ?',
              [existing['visit_id']],
            );
            return Ok<VisitSession>(_toVisit(rows.single)!);
          }
          return err(FailureCode.conflict, 'visit already active');
        }
      }

      if (location == VisitLocation.indoor) {
        final failure = await invitationFailure(invitationToken);
        if (failure != null) {
          return err(FailureCode.forbidden, failure);
        }
        if (!receptionAllowed) {
          return err(FailureCode.unavailable, 'host absent');
        }
      }
      // 容量：同户最多 4 个名额（含暂停重连保留）；计数+插入在同一写事务内原子。
      final countRows = await tx.query(
        "SELECT COUNT(*) AS c FROM world_visits "
        "WHERE host_owner_id = ? AND status = 'active'",
        [hostOwnerId],
      );
      if ((countRows.single['c'] as int) >= maxVisitorsPerHost) {
        return err(FailureCode.conflict, 'visit capacity reached');
      }
      if (location == VisitLocation.indoor && invitationToken != null) {
        final consumed = await tx.execute(
          'UPDATE world_invitations SET consumed_at = ? '
          'WHERE token = ? AND consumed_at IS NULL AND revoked_at IS NULL',
          [nowIso, invitationToken],
        );
        if (consumed == 0) {
          return err(FailureCode.forbidden, 'invitation_used');
        }
      }
      final visitId = 'visit_${now.microsecondsSinceEpoch}_${++_seq}';
      await tx.execute(
        'UPDATE world_presence SET space_id=?, motion=?, location=?, cell_id=NULL, '
        'updated_at=? WHERE resident_id=?',
        [
          hostSpace,
          PresenceMotion.idle.wire,
          location.wire,
          nowIso,
          visitorId,
        ],
      );
      await tx.execute(
        'INSERT INTO world_visits('
        'visit_id, visitor_id, host_owner_id, location, status, started_at, ended_at, '
        'expires_at, last_seen_at, ended_reason, invitation_token'
        ') VALUES(?,?,?,?,?,?,NULL,?,?,NULL,?)',
        [
          visitId,
          visitorId,
          hostOwnerId,
          location.wire,
          VisitStatus.active.wire,
          nowIso,
          now.add(visitTtl).toIso8601String(),
          nowIso,
          location == VisitLocation.indoor ? invitationToken : null,
        ],
      );
      await audit(PresenceEventAction.visitStarted, visitId);
      return Ok<VisitSession>(
        VisitSession(
          visitId: visitId,
          visitorId: visitorId,
          hostOwnerId: hostOwnerId,
          location: location,
          status: VisitStatus.active,
          startedAt: now,
          endedAt: null,
          expiresAt: now.add(visitTtl),
        ),
      );
    });
    if (result.isErr) {
      // 事务外补记失败审计（固定原因码）。
      final message = result.failureOrNull?.message ?? '';
      final action = switch (message) {
        'blocked' => PresenceEventAction.visitBlocked,
        'not friends' => PresenceEventAction.visitNotFriend,
        'visit capacity reached' => PresenceEventAction.visitCapacityRejected,
        'host absent' => PresenceEventAction.visitHostAbsent,
        'indoor requires invitation' ||
        'invitation_used' ||
        'invitation_revoked' ||
        'invitation_expired' => PresenceEventAction.visitDoorLocked,
        _ => null,
      };
      if (action != null) {
        await _log(action, visitorId, hostOwnerId, null);
      }
    }
    return result;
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
  Future<Result<VisitSession>> endVisit(String visitId, {String? endedReason}) =>
      _finish(
        visitId,
        VisitStatus.ended,
        PresenceEventAction.visitEnded,
        endedReason: endedReason,
      );

  @override
  Future<Result<VisitSession>> timeoutVisit(
    String visitId, {
    String? endedReason,
  }) => _finish(
    visitId,
    VisitStatus.timedOut,
    PresenceEventAction.visitTimeoutHome,
    endedReason: endedReason,
  );

  @override
  Future<List<VisitSession>> expiredActiveVisits({
    required DateTime now,
    int limit = 16,
  }) async {
    final nowIso = now.toUtc().toIso8601String();
    final rows = await database.query(
      "SELECT * FROM world_visits WHERE status = 'active' AND ("
      '(expires_at IS NOT NULL AND expires_at <= ?) OR '
      '(paused_until IS NOT NULL AND paused_until <= ?)'
      ') ORDER BY started_at LIMIT ?',
      [nowIso, nowIso, limit],
    );
    final visits = <VisitSession>[];
    for (final row in rows) {
      final visit = _toVisit(row);
      if (visit != null) visits.add(visit);
    }
    return List<VisitSession>.unmodifiable(visits);
  }

  @override
  Future<List<VisitSession>> blockedActiveVisits({int limit = 16}) async {
    final rows = await database.query(
      "SELECT * FROM world_visits WHERE status = 'active' "
      'ORDER BY started_at LIMIT ?',
      [limit],
    );
    final out = <VisitSession>[];
    for (final row in rows) {
      final visit = _toVisit(row);
      if (visit == null) continue;
      try {
        if (await _policy.isBlocked(visit.visitorId, visit.hostOwnerId)) {
          out.add(visit);
        }
      } catch (_) {
        // 策略读取失败：跳过本轮，下一 tick 重试。
      }
    }
    return List<VisitSession>.unmodifiable(out);
  }

  @override
  Future<bool> hasVisitedSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    final rows = await database.query(
      'SELECT 1 FROM world_visits v '
      'LEFT JOIN world_presence hp ON hp.resident_id = v.host_owner_id '
      'WHERE v.visitor_id = ? '
      'AND COALESCE(hp.home_space_id, v.host_owner_id) = ? LIMIT 1',
      [visitorId, spaceId],
    );
    return rows.isNotEmpty;
  }

  @override
  Future<bool> markGreetingSent(String visitId, DateTime now) async {
    final updated = await database.execute(
      "UPDATE world_visits SET greeting_sent_at = ? "
      "WHERE visit_id = ? AND greeting_sent_at IS NULL AND status = 'active'",
      [now.toUtc().toIso8601String(), visitId],
    );
    return updated == 1;
  }

  @override
  Future<bool> clearGreetingSent(String visitId) async {
    final updated = await database.execute(
      'UPDATE world_visits SET greeting_sent_at = NULL WHERE visit_id = ?',
      [visitId],
    );
    return updated == 1;
  }

  @override
  Future<void> recordInteract({
    required String spaceId,
    required String actorId,
    required String action,
    required String objectId,
    required int objectRevision,
    String? state,
    String? claimId,
    String? reason,
  }) async {
    final details = <String, Object?>{
      'action': action,
      'objectId': objectId,
      'objectRevision': objectRevision,
    };
    if (state != null) details['state'] = state;
    if (claimId != null) details['claimId'] = claimId;
    if (reason != null) details['reason'] = reason;
    await _log(
      PresenceEventAction.interactAction,
      actorId,
      spaceId,
      null,
      details: details,
    );
  }

  Future<Result<VisitSession>> _finish(
    String visitId,
    VisitStatus status,
    String action, {
    String? endedReason,
  }) async {
    final rows = await database.query(
      'SELECT * FROM world_visits WHERE visit_id = ?',
      [visitId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'visit not found');
    final visit = _toVisit(rows.single);
    if (visit == null) return err(FailureCode.internal, 'corrupt visit row');
    if (!visit.isActive) return err(FailureCode.conflict, 'visit not active');
    final now = clock.now().toUtc();
    final reason =
        endedReason ??
        (status == VisitStatus.timedOut ? 'visit_timeout' : 'visit_ended');
    await database.execute(
      'UPDATE world_visits SET status=?, ended_at=?, ended_reason=?, '
      'paused_at=NULL, paused_until=NULL WHERE visit_id=?',
      [status.wire, now.toIso8601String(), reason, visitId],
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
        expiresAt: visit.expiresAt,
        endedReason: reason,
      ),
    );
  }

  @override
  Future<List<VisitSession>> pauseVisitsForDisconnect({
    required String visitorId,
    required DateTime now,
    required Duration pauseWindow,
  }) async {
    final current = now.toUtc();
    final nowIso = current.toIso8601String();
    final until = current.add(pauseWindow);
    return database.transaction((tx) async {
      final rows = await tx.query(
        "SELECT * FROM world_visits WHERE visitor_id = ? AND status = 'active' "
        'AND paused_at IS NULL ORDER BY started_at',
        [visitorId],
      );
      if (rows.isEmpty) return const <VisitSession>[];
      final presenceRows = await tx.query(
        'SELECT space_id, home_space_id, x, y, z, cell_id, yaw '
        'FROM world_presence WHERE resident_id = ?',
        [visitorId],
      );
      final presence = presenceRows.isEmpty ? null : presenceRows.single;
      final home = presence == null
          ? visitorId
          : presence['home_space_id'] as String;
      final paused = <VisitSession>[];
      for (final row in rows) {
        final visit = _toVisit(row);
        if (visit == null) continue;
        await tx.execute(
          'UPDATE world_visits SET paused_at=?, paused_until=?, paused_x=?, '
          'paused_y=?, paused_z=?, paused_cell_id=?, paused_yaw=? WHERE visit_id=?',
          [
            nowIso,
            until.toIso8601String(),
            presence?['x'] ?? 0.0,
            presence?['y'] ?? 0.0,
            presence?['z'] ?? 0.5,
            presence?['cell_id'],
            presence?['yaw'],
            visit.visitId,
          ],
        );
        await tx.execute(
          'INSERT INTO world_presence_events('
          'action, visitor_id, host_owner_id, visit_id, at, details'
          ') VALUES(?,?,?,?,?,?)',
          [
            PresenceEventAction.visitPaused,
            visitorId,
            visit.hostOwnerId,
            visit.visitId,
            nowIso,
            jsonEncode(<String, Object?>{
              'until': until.toIso8601String(),
            }),
          ],
        );
        paused.add(
          VisitSession(
            visitId: visit.visitId,
            visitorId: visit.visitorId,
            hostOwnerId: visit.hostOwnerId,
            location: visit.location,
            status: visit.status,
            startedAt: visit.startedAt,
            endedAt: null,
            expiresAt: visit.expiresAt,
            pausedAt: current,
            pausedUntil: until,
          ),
        );
      }
      if (paused.isNotEmpty) {
        // 隐藏离线人：presence 回自家安全兜底（暂停期间不授予访问、重连恢复原位）。
        await tx.execute(
          'UPDATE world_presence SET space_id=?, x=0, y=0, z=0.5, motion=?, '
          'location=NULL, cell_id=NULL, yaw=NULL, updated_at=? '
          'WHERE resident_id=?',
          [home, PresenceMotion.idle.wire, nowIso, visitorId],
        );
      }
      return List<VisitSession>.unmodifiable(paused);
    });
  }

  @override
  Future<VisitSession?> pausedVisitInSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    final rows = await database.query(
      "SELECT * FROM world_visits WHERE visitor_id = ? AND status = 'active' "
      'AND paused_until IS NOT NULL ORDER BY started_at',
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

  @override
  Future<Result<VisitSession>> resumePausedVisit({
    required String visitId,
    required DateTime now,
    VisitLocation? location,
    String? invitationToken,
  }) async {
    final current = now.toUtc();
    final nowIso = current.toIso8601String();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM world_visits WHERE visit_id = ?',
        [visitId],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'visit not found');
      final visit = _toVisit(rows.single);
      if (visit == null) return err(FailureCode.internal, 'corrupt visit row');
      if (!visit.isActive) return err(FailureCode.conflict, 'visit not active');
      final pausedUntil = visit.pausedUntil;
      if (pausedUntil == null) {
        return err(FailureCode.conflict, 'visit not paused');
      }
      if (!pausedUntil.isAfter(current)) {
        return err(FailureCode.conflict, 'visit reconnect window expired');
      }
      final targetLocation = location ?? visit.location;
      if (targetLocation == VisitLocation.indoor &&
          visit.location != VisitLocation.indoor &&
          invitationToken != null) {
        final consumed = await tx.execute(
          'UPDATE world_invitations SET consumed_at = ? '
          'WHERE token = ? AND consumed_at IS NULL AND revoked_at IS NULL',
          [nowIso, invitationToken],
        );
        if (consumed == 0) {
          return err(FailureCode.forbidden, 'invitation_used');
        }
      }
      await tx.execute(
        'UPDATE world_visits SET location=?, paused_at=NULL, paused_until=NULL, '
        'last_seen_at=?, invitation_token=COALESCE(?, invitation_token) '
        'WHERE visit_id=?',
        [
          targetLocation.wire,
          nowIso,
          targetLocation == VisitLocation.indoor &&
                  visit.location != VisitLocation.indoor
              ? invitationToken
              : null,
          visitId,
        ],
      );
      final hostRows = await tx.query(
        'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
        [visit.hostOwnerId],
      );
      final hostSpace = hostRows.isEmpty
          ? visit.hostOwnerId
          : hostRows.single['home_space_id'] as String;
      final pause = rows.single;
      await tx.execute(
        'UPDATE world_presence SET space_id=?, x=?, y=?, z=?, motion=?, '
        'location=?, cell_id=?, yaw=?, updated_at=? WHERE resident_id=?',
        [
          hostSpace,
          pause['paused_x'] ?? 0.0,
          pause['paused_y'] ?? 0.0,
          pause['paused_z'] ?? 0.5,
          PresenceMotion.idle.wire,
          targetLocation.wire,
          pause['paused_cell_id'],
          pause['paused_yaw'],
          nowIso,
          visit.visitorId,
        ],
      );
      await tx.execute(
        'INSERT INTO world_presence_events('
        'action, visitor_id, host_owner_id, visit_id, at, details'
        ') VALUES(?,?,?,?,?,?)',
        [
          PresenceEventAction.visitResumed,
          visit.visitorId,
          visit.hostOwnerId,
          visitId,
          nowIso,
          '{}',
        ],
      );
      final updatedRows = await tx.query(
        'SELECT * FROM world_visits WHERE visit_id = ?',
        [visitId],
      );
      return Ok<VisitSession>(_toVisit(updatedRows.single)!);
    });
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
