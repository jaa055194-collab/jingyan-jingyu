import 'dart:async';
import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../app/shell_view_model.dart';
import '../../net/friends_api.dart';
import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import 'home_sync.dart';
import 'own_villa_layout.dart';
import 'street3d_protocol.dart';
import 'street3d_source.dart';
import 'world_sync.dart';

/// Encrypted local world cache + offline street source + own-villa editing.
///
/// Only the signed-in account and its own AIs are ever cached. Friends and
/// visitors may be shown while online but are never written to disk. The cache
/// lives in a [ClientPersistence] section (on Android the Keystore vault).
class OfflineWorldDataSource
    implements
        Street3DVisitSource,
        Street3DWorldSyncSource,
        Street3DWalkSource,
        Street3DDoorSource,
        Street3DIndoorWalkSource,
        Street3DHomeSyncSource,
        Street3DHomeResubscribeSource,
        Street3DInteractSource,
        Street3DRecoverySource {
  OfflineWorldDataSource({
    required ClientPersistence storage,
    required String selfId,
    required List<ShellOwnedAi> ownAis,
    WorldApi Function()? api,
    required bool Function() isOnline,
    Future<List<FriendContact>> Function()? readFriends,
    WorldSyncController? worldSync,
    HomeSyncController? homeSync,
  }) : this._(
         storage,
         selfId,
         List<ShellOwnedAi>.unmodifiable(ownAis),
         api,
         isOnline,
         readFriends,
         worldSync,
         homeSync,
       );

  OfflineWorldDataSource._(
    this._storage,
    this._selfId,
    this._ownAis,
    this._api,
    this._isOnline,
    this._readFriends,
    this._worldSync,
    this._homeSync,
  );

  /// Persistence section key; one section per account store.
  static const String cacheSection = 'world.cache.v1';

  /// Bounds from the street protocol: at most 12 villas / 8 residents.
  static const int maxCachedSpaces = street3dMaxSpaces;
  static const int maxCachedResidents = street3dMaxResidents;

  /// Host RoomStyle wire value -> Chinese label (display order).
  static const Map<String, String> villaStyleLabels = ownVillaStyleLabels;

  final ClientPersistence _storage;
  final String _selfId;
  final List<ShellOwnedAi> _ownAis;
  final WorldApi Function()? _api;
  final bool Function() _isOnline;
  final Future<List<FriendContact>> Function()? _readFriends;
  final WorldSyncController? _worldSync;
  final HomeSyncController? _homeSync;

  bool _offline = false;
  DateTime? _cachedAt;
  bool _pendingVillaSync = false;
  String? _failedNotice;
  WorldSpaceLayout? _cachedOwnVilla;
  _WorldCache? _cache;
  final SerialOperations _operations = SerialOperations();
  final Map<String, int> _displayVersions = {};

  /// Whether the most recent [loadStreet] came from the local cache.
  bool get offline => _offline;

  @override
  bool get visitAvailable => _onlineApi() != null;

  @override
  WorldSyncController? get worldSync => _worldSync;

  /// R3/W3：runtime 的室内首页控制器（同一事件流喂入）。
  @override
  HomeSyncController? get homeSync => _homeSync;

  // ---- online walk / doors (R3/W3) -----------------------------------------
  //
  // 这些能力只在宿主在线时可用；离线时 getter 为 false，页面保留本地内景与
  // 本地玩家，绝不伪造宿主权威位置/门状态。真正的调用在离线时抛 unavailable，
  // 与既有 visit/worldSync 上行口径一致。

  @override
  bool get walkAvailable => _onlineApi() != null;

  @override
  bool get doorAvailable => _onlineApi() != null;

  @override
  bool get indoorWalkAvailable => _onlineApi() != null;

  @override
  bool get homeResubscribeAvailable => _onlineApi() != null;

  // R3/W5：固定交互与恢复快照同样只在线可用；离线时能力为 false（页面只读，
  // 不本地假装占用/搬动），真正调用会抛 unavailable。
  @override
  bool get interactAvailable => _onlineApi() != null;

  @override
  bool get recoveryAvailable => _onlineApi() != null;

  @override
  Future<WorldInteractReceipt> interact({
    required String spaceId,
    required String commandId,
    required String action,
    required String objectId,
    String? slotId,
    int? expectedObjectRevision,
    int? layoutVersion,
    WorldInteractTarget? target,
  }) async => _requireOnlineApi().interact(
    spaceId: spaceId,
    commandId: commandId,
    action: action,
    objectId: objectId,
    slotId: slotId,
    expectedObjectRevision: expectedObjectRevision,
    layoutVersion: layoutVersion,
    target: target,
  );

  @override
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) async =>
      _requireOnlineApi().interactHeartbeat(spaceId: spaceId, claimIds: claimIds);

  @override
  Future<WorldSpaceRecovery> recovery({required String spaceId}) async =>
      _requireOnlineApi().recovery(spaceId);

  /// R3/W3 重连恢复：重新登记当前室内订阅（带 afterSeq/epoch 续传）。离线时抛
  /// unavailable，页面保持冻结等待连接恢复。
  @override
  Future<WorldSubscriptionReceipt> resubscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async => _requireOnlineApi().subscribeHome(
    spaceId: spaceId,
    afterSeq: afterSeq,
    epoch: epoch,
  );

  WorldApi _requireOnlineApi() {
    final api = _onlineApi();
    if (api == null) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'host offline'),
      );
    }
    return api;
  }

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) async =>
      _requireOnlineApi().walkSelf(spaceId: 'street', dx: dx, dz: dz, seq: seq);

  @override
  Future<WorldWalkSnapshot> indoorWalk({
    required String spaceId,
    required String? cellId,
    required double dx,
    required double dz,
    required int seq,
  }) async => _requireOnlineApi().walkSelf(
    spaceId: spaceId,
    dx: dx,
    dz: dz,
    cellId: cellId,
    location: 'indoor',
    seq: seq,
  );

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async => _requireOnlineApi().enterHome(spaceId: spaceId, doorId: doorId);

  @override
  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  }) async => _requireOnlineApi().interactDoor(
    spaceId: spaceId,
    doorId: doorId,
    open: open,
  );

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) async => _requireOnlineApi().roomChange(
    spaceId: spaceId,
    roomId: roomId,
    seq: seq,
  );

  @override
  Future<void> watchSpaces(List<String> spaceIds) async {
    final api = _onlineApi();
    if (api == null) return; // 离线：无推送，页面走轮询降级
    try {
      await api.worldWatch(spaceIds);
    } on HostRequestException {
      // 旧宿主 404 / 不可用：静默回退轮询，不打断页面。
    }
  }

  @override
  Future<WorldActionResult> sendAction({
    required String commandId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
  }) async {
    final api = _onlineApi();
    if (api == null) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'host offline'),
      );
    }
    return api.worldAction(
      commandId: commandId,
      kind: kind,
      spaceId: spaceId,
      targetId: targetId,
      cellId: cellId,
    );
  }

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
    String location = 'yard',
    String? invitationToken,
  }) async {
    final api = _onlineApi();
    if (api == null) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'host offline'),
      );
    }
    return api.startJourney(
      hostOwnerId: hostOwnerId,
      location: location,
      graph: graph,
      invitationToken: invitationToken,
    );
  }

  @override
  Future<WorldJourney?> currentVisit() async {
    final api = _onlineApi();
    if (api == null) return null;
    return api.currentJourney();
  }

  /// When the shown cache was written (UTC); null without cache data.
  DateTime? get cachedAt => _cachedAt;

  /// Whether the owner's villa has local edits waiting for a host sync.
  bool get pendingVillaSync => _pendingVillaSync;

  /// Honest notice when a sync failed for a permanent reason; null otherwise.
  String? get failedNotice => _failedNotice;

  /// The locally known owner villa (pending edits first, then the last receipt).
  WorldSpaceLayout? get cachedOwnVilla => _cachedOwnVilla;

  /// Space ids whose data may ever reach the disk, in street order.
  List<String> get _spaceOrder => [
    _selfId,
    for (final ai in _ownAis)
      if (!ai.disabled) ai.accountId,
  ];

  Set<String> get _allowedIds => _spaceOrder.toSet();

  Future<T> _serial<T>(Future<T> Function() operation) =>
      _operations.run(operation);

  // ---- cache ---------------------------------------------------------------

  Future<_WorldCache> _readCache() async {
    final cached = _cache;
    if (cached != null) return cached;
    final parsed = await _parseCache();
    _cache = parsed;
    _cachedAt = parsed.at;
    return parsed;
  }

  Future<_WorldCache> _parseCache() async {
    final snapshot = await _storage.read();
    final raw = snapshot?[cacheSection];
    if (raw is! Map || raw['version'] != 1) return _WorldCache();
    DateTime? at;
    final atRaw = raw['at'];
    if (atRaw is String) {
      try {
        final parsed = DateTime.parse(atRaw);
        if (parsed.isUtc) at = parsed;
      } on FormatException {
        at = null;
      }
    }
    final cache = _WorldCache(at: at);
    final layoutsRaw = raw['layouts'];
    if (layoutsRaw is Map) {
      for (final entry in layoutsRaw.entries) {
        final key = entry.key;
        if (key is! String || !_allowedIds.contains(key)) continue;
        try {
          final layout = WorldSpaceLayout.fromJson(entry.value);
          if (layout.spaceId != key) continue;
          cache.layouts[key] = layout;
        } on FormatException {
          // One bad row must not hide the rest of the cache.
        }
      }
    }
    final presenceRaw = raw['presence'];
    if (presenceRaw is Map) {
      for (final entry in presenceRaw.entries) {
        final key = entry.key;
        final rows = entry.value;
        if (key is! String || !_allowedIds.contains(key) || rows is! List) {
          continue;
        }
        final records = <WorldPresenceRecord>[];
        final seen = <String>{};
        for (final row in rows) {
          try {
            final record = WorldPresenceRecord.fromJson(row);
            if (record.spaceId != key ||
                !_allowedIds.contains(record.residentId) ||
                !seen.add(record.residentId)) {
              continue;
            }
            records.add(record);
          } on FormatException {
            // Tolerate bad presence rows; positions are best-effort anyway.
          }
        }
        if (records.isNotEmpty) {
          cache.presence[key] = _boundedRecords(records);
        }
      }
    }
    final pendingRaw = raw['pendingVilla'];
    if (pendingRaw != null) {
      if (pendingRaw is! Map) {
        throw const FormatException('本机待同步别墅数据无效');
      }
      final WorldSpaceLayout pending;
      try {
        pending = WorldSpaceLayout.fromJson(pendingRaw);
      } on FormatException {
        throw const FormatException('本机待同步别墅数据无效');
      }
      if (pending.spaceId != _selfId) {
        throw const FormatException('本机待同步别墅空间无效');
      }
      cache.pendingVilla = pending;
    }
    return cache;
  }

  Future<void> _persist(_WorldCache cache) async {
    final at = DateTime.now().toUtc();
    cache.at = at;
    final layouts = <String, Object?>{};
    for (final id in _spaceOrder) {
      if (layouts.length >= maxCachedSpaces) break;
      final layout = cache.layouts[id];
      if (layout != null) layouts[id] = _layoutJson(layout);
    }
    final presence = <String, Object?>{};
    for (final id in _spaceOrder) {
      final records = cache.presence[id];
      if (records == null || records.isEmpty) continue;
      presence[id] = [
        for (final record in _boundedRecords(records)) _recordJson(record),
      ];
    }
    final pending = cache.pendingVilla;
    await writeClientSection(_storage, cacheSection, <String, Object?>{
      'version': 1,
      'at': at.toIso8601String(),
      'layouts': layouts,
      'presence': presence,
      if (pending != null) 'pendingVilla': _layoutJson(pending),
    });
    _cache = cache;
    _cachedAt = at;
  }

  /// Cache writes are best-effort; a failed cache must not hide live data.
  Future<void> _persistBestEffort(_WorldCache cache) async {
    try {
      await _persist(cache);
    } catch (_) {
      _cache = cache;
      _cachedAt = cache.at;
    }
  }

  static List<WorldPresenceRecord> _boundedRecords(
    List<WorldPresenceRecord> records,
  ) {
    if (records.length <= maxCachedResidents) {
      return List<WorldPresenceRecord>.unmodifiable(records);
    }
    final newestFirst = [...records]
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List<WorldPresenceRecord>.unmodifiable(
      newestFirst.take(maxCachedResidents).toList(growable: false),
    );
  }

  static Map<String, Object?> _layoutJson(WorldSpaceLayout layout) => {
    'spaceId': layout.spaceId,
    'version': layout.version,
    'style': layout.style,
    'mainColor': layout.mainColor,
    'rooms': [
      for (final room in layout.rooms)
        {
          'roomId': room.roomId,
          'name': room.name,
          'furniture': [
            for (final item in room.furniture)
              {
                'itemId': item.itemId,
                'assetId': item.assetId,
                'x': item.x,
                'y': item.y,
                'z': item.z,
                'rotation': item.rotation,
              },
          ],
        },
    ],
    'updatedAt': layout.updatedAt.toUtc().toIso8601String(),
  };

  static Map<String, Object?> _recordJson(WorldPresenceRecord record) => {
    'residentId': record.residentId,
    'spaceId': record.spaceId,
    'position': {'x': record.x, 'y': record.y, 'z': record.z},
    'motion': record.motion,
    'updatedAt': record.updatedAt.toUtc().toIso8601String(),
  };

  // ---- street --------------------------------------------------------------

  @override
  Future<Street3DStreet> loadStreet() => _serial(_loadStreet);

  Future<Street3DStreet> _loadStreet() async {
    final cache = await _readCache();
    final api = _onlineApi();
    if (api != null) {
      try {
        final hostStreet = await _readHostStreet(api);
        final next = cache.copy();
        final seen = <String>{};
        for (final space in hostStreet.spaces) {
          final id = space.layout.spaceId;
          if (!_allowedIds.contains(id)) continue;
          next.layouts[id] = space.layout;
          seen.add(id);
        }
        for (final id in _allowedIds) {
          if (seen.contains(id) || hostStreet.failedSpaceIds.contains(id)) {
            continue;
          }
          // Read without error but absent from the street = 404 (no villa):
          // drop a stale cached row. Failed reads keep the old row so a
          // transient error cannot erase a villa from the offline cache.
          next.layouts.remove(id);
        }
        await _persistBestEffort(next);
        final display = _overlayPending(hostStreet, next.pendingVilla);
        _offline = false;
        _pendingVillaSync = next.pendingVilla != null;
        _cachedOwnVilla = next.pendingVilla ?? next.layouts[_selfId];
        return display;
      } catch (error) {
        if (!cache.hasContent) rethrow;
        return _streetFromCache(cache);
      }
    }
    return _streetFromCache(cache);
  }

  WorldApi? _onlineApi() {
    final api = _api;
    if (api == null || !_isOnline()) return null;
    return api();
  }

  Future<Street3DStreet> _readHostStreet(WorldApi api) {
    final readFriends = _readFriends ?? () => FriendsApi(api.connection).list();
    return HostStreet3DDataSource(
      selfId: _selfId,
      ownAis: _ownAis,
      readLayout: api.layout,
      readPresence: api.presence,
      readFriends: readFriends,
    ).loadStreet();
  }

  Street3DStreet _overlayPending(
    Street3DStreet street,
    WorldSpaceLayout? pending,
  ) {
    final display = <Street3DSpace>[];
    var placed = false;
    for (final space in street.spaces) {
      if (pending != null && space.layout.spaceId == _selfId) {
        display.add(
          Street3DSpace(
            layout: pending,
            slot: space.slot,
            label: space.label,
            relation: space.relation,
          ),
        );
        placed = true;
      } else {
        display.add(space);
      }
    }
    if (pending != null && !placed) {
      display.insert(
        0,
        Street3DSpace(
          layout: pending,
          slot: 0,
          label: '我的别墅',
          relation: Street3DRelation.self,
        ),
      );
      while (display.length > street3dMaxSpaces) {
        display.removeLast();
      }
      for (var i = 0; i < display.length; i++) {
        final space = display[i];
        display[i] = Street3DSpace(
          layout: space.layout,
          slot: i,
          label: space.label,
          relation: space.relation,
        );
      }
    }
    return Street3DStreet(
      spaces: _stampSpaces(display),
      people: street.people,
      failedSpaces: street.failedSpaces,
      failedSpaceIds: street.failedSpaceIds,
      friendsFailed: street.friendsFailed,
      offline: false,
      cachedAt: _cachedAt,
      pendingVillaSync: pending != null,
      syncNotice: _failedNotice,
    );
  }

  /// Give every space its own strictly increasing page display version.
  ///
  /// The page rebuilds a villa only when `version` grows; after a draft sync the
  /// host receipt can equal the draft version, so the next render still needs a
  /// larger version to rebuild the new style.
  List<Street3DSpace> _stampSpaces(Iterable<Street3DSpace> spaces) {
    final stamped = <Street3DSpace>[];
    for (final space in spaces) {
      final id = space.layout.spaceId;
      final base = space.layout.version;
      final last = _displayVersions[id] ?? 0;
      final displayVersion = last >= base ? last + 1 : base;
      _displayVersions[id] = displayVersion;
      stamped.add(
        Street3DSpace(
          layout: space.layout,
          slot: space.slot,
          label: space.label,
          relation: space.relation,
          displayVersion: displayVersion,
        ),
      );
    }
    return List<Street3DSpace>.unmodifiable(stamped);
  }

  Street3DStreet _streetFromCache(_WorldCache cache) {
    final spaces = <Street3DSpace>[];
    final pending = cache.pendingVilla;
    for (final id in _spaceOrder) {
      if (spaces.length >= maxCachedSpaces) break;
      final layout = id == _selfId && pending != null
          ? pending
          : cache.layouts[id];
      if (layout == null) continue;
      final isSelf = id == _selfId;
      spaces.add(
        Street3DSpace(
          layout: layout,
          slot: spaces.length,
          label: isSelf ? '我的别墅' : _aiLabel(id),
          relation: isSelf ? Street3DRelation.self : Street3DRelation.ownAi,
        ),
      );
    }
    if (spaces.isEmpty) {
      // A returning account can enter a local starter home before the first
      // host sync. It is deliberately memory-only: browsing must not create a
      // pending upload; only saveOwnVilla persists and queues an explicit edit.
      spaces.add(
        Street3DSpace(
          layout: WorldSpaceLayout(
            spaceId: _selfId,
            version: 1,
            style: 'seaside',
            mainColor: null,
            rooms: const [
              WorldRoomLayout(
                roomId: 'room-1',
                name: '客厅',
                furniture: [
                  WorldFurniturePlacement(
                    itemId: 'starter-sofa',
                    assetId: 'preset:seaside:sofa',
                    x: -1,
                    y: 0,
                    z: 1,
                    rotation: 0,
                  ),
                  WorldFurniturePlacement(
                    itemId: 'starter-table',
                    assetId: 'preset:seaside:table',
                    x: 1,
                    y: 0,
                    z: 1,
                    rotation: 0,
                  ),
                ],
              ),
            ],
            updatedAt: cache.at ?? DateTime.now().toUtc(),
          ),
          slot: 0,
          label: '我的家（本机）',
          relation: Street3DRelation.self,
        ),
      );
    }
    final people = <String, Street3DPerson>{
      _selfId: const Street3DPerson('我', Street3DRole.self),
      for (final ai in _ownAis)
        if (!ai.disabled)
          ai.accountId: Street3DPerson(ai.displayName, Street3DRole.ownAi),
    };
    _offline = true;
    _cachedAt = cache.at;
    _pendingVillaSync = pending != null;
    _cachedOwnVilla = pending ?? cache.layouts[_selfId];
    return Street3DStreet(
      spaces: _stampSpaces(spaces),
      people: people,
      offline: true,
      cachedAt: cache.at,
      pendingVillaSync: pending != null,
      syncNotice: _failedNotice,
    );
  }

  String _aiLabel(String accountId) {
    for (final ai in _ownAis) {
      if (ai.accountId == accountId) return ai.displayName;
    }
    return accountId;
  }

  // ---- presence ------------------------------------------------------------

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) =>
      _serial(() => _presence(spaceIds));

  Future<List<WorldPresenceRecord>> _presence(List<String> spaceIds) async {
    final cache = await _readCache();
    final api = _onlineApi();
    if (api != null) {
      try {
        final requested = <String>{...spaceIds, 'street'}.toList();
        final lists = await Future.wait([
          for (final id in requested) _positions(api, id),
        ]);
        final next = cache.copy();
        for (var i = 0; i < spaceIds.length; i++) {
          final id = spaceIds[i];
          if (!_allowedIds.contains(id)) continue;
          final filtered = <WorldPresenceRecord>[];
          final seen = <String>{};
          for (final record in lists[i]) {
            if (record.spaceId != id ||
                !_allowedIds.contains(record.residentId) ||
                !seen.add(record.residentId)) {
              continue;
            }
            filtered.add(record);
          }
          if (filtered.isEmpty) {
            next.presence.remove(id);
          } else {
            next.presence[id] = _boundedRecords(filtered);
          }
        }
        await _persistBestEffort(next);
        return _merge(lists);
      } catch (error) {
        if (!_isTransient(error)) rethrow;
        return _cachedPresence(cache, spaceIds);
      }
    }
    return _cachedPresence(cache, spaceIds);
  }

  Future<List<WorldPresenceRecord>> _positions(
    WorldApi api,
    String spaceId,
  ) async {
    try {
      return await api.presence(spaceId);
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) {
        return const <WorldPresenceRecord>[];
      }
      rethrow;
    }
  }

  List<WorldPresenceRecord> _cachedPresence(
    _WorldCache cache,
    List<String> spaceIds,
  ) {
    final seen = <String>{};
    final records = <WorldPresenceRecord>[];
    for (final id in spaceIds) {
      for (final record
          in cache.presence[id] ?? const <WorldPresenceRecord>[]) {
        if (!_allowedIds.contains(record.residentId)) continue;
        if (seen.add(record.residentId)) records.add(record);
      }
    }
    if (records.isEmpty) return _syntheticPresence(cache, spaceIds);
    return List<WorldPresenceRecord>.unmodifiable(records);
  }

  /// The host has no presence-write route, so an empty offline cache would
  /// otherwise show no residents at all. Keep the signed-in account and its
  /// enabled AIs visible as idle actors at home; cached positions win.
  List<WorldPresenceRecord> _syntheticPresence(
    _WorldCache cache,
    List<String> spaceIds,
  ) {
    final requested = spaceIds.toSet();
    final at = cache.at ?? DateTime.now().toUtc();
    final records = <WorldPresenceRecord>[];
    if (requested.contains(_selfId)) {
      records.add(
        WorldPresenceRecord(
          residentId: _selfId,
          spaceId: _selfId,
          x: 0,
          y: 0,
          z: 0,
          motion: 'idle',
          updatedAt: at,
        ),
      );
    }
    var aiIndex = 0;
    for (final ai in _ownAis) {
      if (ai.disabled) continue;
      aiIndex += 1;
      final home = cache.layouts.containsKey(ai.accountId)
          ? ai.accountId
          : _selfId;
      if (!requested.contains(home)) continue;
      records.add(
        WorldPresenceRecord(
          residentId: ai.accountId,
          spaceId: home,
          x: 1.5 * aiIndex,
          y: 0,
          z: -2,
          motion: 'idle',
          updatedAt: at,
        ),
      );
    }
    return List<WorldPresenceRecord>.unmodifiable(records);
  }

  static List<WorldPresenceRecord> _merge(
    List<List<WorldPresenceRecord>> lists,
  ) {
    final seen = <String>{};
    final records = <WorldPresenceRecord>[];
    for (final list in lists) {
      for (final record in list) {
        if (seen.add(record.residentId)) records.add(record);
      }
    }
    return List<WorldPresenceRecord>.unmodifiable(records);
  }

  // ---- own villa -----------------------------------------------------------

  /// Generate a deterministic five-style villa locally, cache it as pending,
  /// and try a best-effort host sync when online (failures stay pending).
  ///
  /// The rooms come from [buildOwnVillaRooms], the same pure builder the
  /// onboarding preview uses, so a previewed villa and a saved villa are the
  /// same content.
  Future<WorldSpaceLayout> saveOwnVilla({
    required String style,
    String? mainColor,
  }) async {
    final layout = await _serial(() async {
      final rooms = await buildOwnVillaRooms(
        style: style,
        mainColor: mainColor,
      );
      final color = mainColor;
      final cache = await _readCache();
      final serverVersion = cache.layouts[_selfId]?.version ?? 0;
      final pendingVersion = cache.pendingVilla?.version ?? 0;
      final version =
          (serverVersion > pendingVersion ? serverVersion : pendingVersion) + 1;
      final next = cache.copy();
      final saved = WorldSpaceLayout(
        spaceId: _selfId,
        version: version,
        style: style,
        mainColor: color,
        rooms: List<WorldRoomLayout>.unmodifiable(rooms),
        updatedAt: DateTime.now().toUtc(),
      );
      next.pendingVilla = saved;
      await _persist(next);
      _pendingVillaSync = true;
      _cachedOwnVilla = saved;
      return saved;
    });
    if (_onlineApi() != null) {
      try {
        await flush();
      } on Exception {
        // A best-effort sync must never turn a successful local save into a
        // user-visible failure; the pending row remains for the next refresh.
      }
    }
    return layout;
  }

  /// Sync the pending villa with the host CAS, idempotently.
  Future<void> flush() => _serial(_flush);

  Future<void> _flush() async {
    final api = _onlineApi();
    if (api == null) return;
    final cache = await _readCache();
    final pending = cache.pendingVilla;
    if (pending == null) {
      _pendingVillaSync = false;
      _cachedOwnVilla = cache.layouts[_selfId];
      return;
    }
    final expectedVersion = cache.layouts[_selfId]?.version ?? 0;
    WorldSpaceLayout receipt;
    try {
      receipt = await api.saveLayout(
        spaceId: _selfId,
        expectedVersion: expectedVersion,
        style: pending.style,
        mainColor: pending.mainColor,
        rooms: pending.rooms,
      );
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.conflict) {
        await _resolveConflict(api, cache, pending);
        return;
      }
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = error.failure.code == FailureCode.notFound
          ? '别墅布局保存失败：空间不可用'
          : '别墅布局同步失败，请稍后重试';
      return;
    } catch (error) {
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = '别墅布局同步失败，请稍后重试';
      return;
    }
    await _acceptReceipt(cache, receipt);
  }

  Future<void> _resolveConflict(
    WorldApi api,
    _WorldCache cache,
    WorldSpaceLayout pending,
  ) async {
    WorldSpaceLayout latest;
    try {
      latest = await api.layout(_selfId);
    } on HostRequestException catch (error) {
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = '别墅布局同步冲突，稍后重试';
      return;
    } catch (error) {
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = '别墅布局同步冲突，稍后重试';
      return;
    }
    if (_sameContent(latest, pending)) {
      await _acceptReceipt(cache, latest);
      return;
    }
    WorldSpaceLayout retried;
    try {
      retried = await api.saveLayout(
        spaceId: _selfId,
        expectedVersion: latest.version,
        style: pending.style,
        mainColor: pending.mainColor,
        rooms: pending.rooms,
      );
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.conflict) {
        _pendingVillaSync = true;
        _failedNotice = '别墅布局同步冲突，稍后重试';
        return;
      }
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = '别墅布局同步失败，请稍后重试';
      return;
    } catch (error) {
      if (_isTransient(error)) return;
      _pendingVillaSync = true;
      _failedNotice = '别墅布局同步失败，请稍后重试';
      return;
    }
    await _acceptReceipt(cache, retried);
  }

  Future<void> _acceptReceipt(
    _WorldCache cache,
    WorldSpaceLayout receipt,
  ) async {
    final next = cache.copy();
    next.layouts[_selfId] = receipt;
    next.pendingVilla = null;
    await _persistBestEffort(next);
    _pendingVillaSync = false;
    _failedNotice = null;
    _cachedOwnVilla = receipt;
  }

  static bool _sameContent(WorldSpaceLayout a, WorldSpaceLayout b) {
    if (a.style != b.style ||
        a.mainColor != b.mainColor ||
        a.rooms.length != b.rooms.length) {
      return false;
    }
    for (var i = 0; i < a.rooms.length; i++) {
      final left = a.rooms[i];
      final right = b.rooms[i];
      if (left.roomId != right.roomId ||
          left.name != right.name ||
          left.furniture.length != right.furniture.length) {
        return false;
      }
      for (var j = 0; j < left.furniture.length; j++) {
        final leftItem = left.furniture[j];
        final rightItem = right.furniture[j];
        if (leftItem.itemId != rightItem.itemId ||
            leftItem.assetId != rightItem.assetId ||
            leftItem.x != rightItem.x ||
            leftItem.y != rightItem.y ||
            leftItem.z != rightItem.z ||
            leftItem.rotation != rightItem.rotation) {
          return false;
        }
      }
    }
    return true;
  }

  static bool _isTransient(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unavailable ||
        FailureCode.rateLimited ||
        FailureCode.internal => true,
        _ => false,
      };
    }
    return error is TimeoutException ||
        error is SocketException ||
        error is HttpException;
  }
}

class _WorldCache {
  _WorldCache({
    this.at,
    Map<String, WorldSpaceLayout>? layouts,
    Map<String, List<WorldPresenceRecord>>? presence,
    this.pendingVilla,
  }) : layouts = layouts ?? <String, WorldSpaceLayout>{},
       presence = presence ?? <String, List<WorldPresenceRecord>>{};

  DateTime? at;
  final Map<String, WorldSpaceLayout> layouts;
  final Map<String, List<WorldPresenceRecord>> presence;
  WorldSpaceLayout? pendingVilla;

  bool get hasContent => layouts.isNotEmpty || pendingVilla != null;

  _WorldCache copy() => _WorldCache(
    at: at,
    layouts: Map<String, WorldSpaceLayout>.of(layouts),
    presence: Map<String, List<WorldPresenceRecord>>.of(presence),
    pendingVilla: pendingVilla,
  );
}
