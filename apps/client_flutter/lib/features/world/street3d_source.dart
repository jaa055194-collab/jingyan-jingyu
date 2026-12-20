import 'package:jingyu_core/jingyu_core.dart';

import '../../app/shell_view_model.dart';
import '../../net/friends_api.dart';
import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import 'home_sync.dart';
import 'street3d_protocol.dart';
import 'world_sync.dart';

/// How the 3D street labels one account, as a villa owner or as a resident.
class Street3DPerson {
  const Street3DPerson(this.label, this.role);

  final String? label;
  final Street3DRole role;
}

/// The villas on the street, and the accounts the page can name.
class Street3DStreet {
  const Street3DStreet({
    required this.spaces,
    this.people = const <String, Street3DPerson>{},
    this.failedSpaces = 0,
    this.failedSpaceIds = const <String>{},
    this.friendsFailed = false,
    this.offline = false,
    this.cachedAt,
    this.pendingVillaSync = false,
    this.syncNotice,
  });

  final List<Street3DSpace> spaces;

  /// Account id -> label and role, used for residents.
  final Map<String, Street3DPerson> people;

  /// Villas whose layout exists but could not be read this time.
  final int failedSpaces;

  /// Space ids of villas that failed this read (not 404/no-villa).
  ///
  /// Offline caching keeps its previous row for these ids so a transient read
  /// failure cannot erase a villa from the encrypted cache.
  final Set<String> failedSpaceIds;

  /// The friend list could not be read, so no friend's villa is shown.
  final bool friendsFailed;

  /// This street came from the encrypted local cache, not a live host read.
  final bool offline;

  /// When the cache shown as [offline] was written; null without cache data.
  final DateTime? cachedAt;

  /// The owner's villa has local edits waiting for a host sync.
  final bool pendingVillaSync;

  /// Honest extra notice from the offline world layer (sync failure etc.).
  final String? syncNotice;

  List<String> get spaceIds => [
    for (final space in spaces) space.layout.spaceId,
  ];

  /// Exports only bounded geometry. The host owns pathfinding, movement time,
  /// and visit admission; the client never supplies a current position.
  Map<String, Object?> visitGraph({
    required String residentId,
    required String hostOwnerId,
  }) {
    bool hasPlot(String id) => spaces.any(
      (space) =>
          space.layout.spaceId == id &&
          space.slot != null &&
          space.slot! >= 0 &&
          space.slot! < street3dSlotCount,
    );
    if (!hasPlot(residentId) || !hasPlot(hostOwnerId)) {
      throw const FormatException('行程双方必须都在当前街区');
    }
    final nodes = <Map<String, Object?>>[];
    final edges = <Map<String, Object?>>[];
    void node(String id, String spaceId, double x, double z) {
      nodes.add({'id': id, 'spaceId': spaceId, 'x': x, 'y': 0.0, 'z': z});
    }

    void edge(String from, String to) {
      edges.add({'from': from, 'to': to, 'bidirectional': true});
    }

    final plotted =
        spaces
            .where(
              (space) =>
                  space.slot != null &&
                  space.slot! >= 0 &&
                  space.slot! < street3dSlotCount,
            )
            .toList()
          ..sort((a, b) => a.slot!.compareTo(b.slot!));
    final columns = <int>{};
    for (final space in plotted) {
      final id = space.layout.spaceId;
      final slot = space.slot!;
      final column = slot ~/ 2;
      final side = slot.isEven ? 1 : -1;
      columns.add(column);
      if (id == residentId || id == hostOwnerId) {
        node('home:$id', id, 0.0, 0.5);
        node('gate:$id', id, 0.0, -7.0);
        if (id == residentId) {
          edge('home:$id', 'gate:$id');
        }
        if (id == hostOwnerId) {
          node('door:$id', id, 0.0, 0.5);
          node('yard:$id', id, 0.0, -3.0);
          edge('home:$id', 'yard:$id');
          edge('yard:$id', 'door:$id');
          edge('yard:$id', 'gate:$id');
        }
        edge('gate:$id', 'street-gate:$id');
      }
      node('street-gate:$id', 'street', 16.0 * column, 5.0 * side);
      edge('street-gate:$id', 'street-cross:$column');
    }
    final sortedColumns = columns.toList()..sort();
    for (final column in sortedColumns) {
      node('street-cross:$column', 'street', 16.0 * column, 0.0);
    }
    for (var i = 1; i < sortedColumns.length; i++) {
      edge(
        'street-cross:${sortedColumns[i - 1]}',
        'street-cross:${sortedColumns[i]}',
      );
    }
    for (final side in [0, 1]) {
      final sameSide = plotted
          .where((space) => space.slot! % 2 == side)
          .toList();
      for (var i = 1; i < sameSide.length; i++) {
        edge(
          'street-gate:${sameSide[i - 1].layout.spaceId}',
          'street-gate:${sameSide[i].layout.spaceId}',
        );
      }
    }
    return {'nodes': nodes, 'edges': edges};
  }

  /// Interior snapshots stay in the owner's plot-local frame. Global street
  /// conversion belongs only to the exterior presence protocol.
  Street3DResident interiorResident(WorldPresenceRecord record) {
    final person = people[record.residentId];
    return Street3DResident(
      record: record,
      label: street3dResidentLabel(record, fallback: person?.label),
      role: person?.role ?? Street3DRole.other,
    );
  }

  Street3DResident resident(WorldPresenceRecord record) {
    final person = people[record.residentId];
    return Street3DResident(
      record: _globalStreetRecord(record),
      label: street3dResidentLabel(record, fallback: person?.label),
      role: person?.role ?? Street3DRole.other,
    );
  }

  /// The renderer interpolates in one global street frame. Villa-local gate and
  /// street-gate snapshots therefore meet at the same world position instead
  /// of teleporting when the host changes coordinate spaces.
  WorldPresenceRecord _globalStreetRecord(WorldPresenceRecord record) {
    if (record.spaceId == 'street') return record;
    for (final space in spaces) {
      if (space.layout.spaceId != record.spaceId) continue;
      final slot = space.slot;
      if (slot == null) return record;
      final column = slot ~/ 2;
      final side = slot.isEven ? 1 : -1;
      return WorldPresenceRecord(
        residentId: record.residentId,
        spaceId: 'street',
        x: 16 * column + side * record.x,
        y: record.y,
        z: 12 * side + side * record.z,
        motion: record.motion,
        updatedAt: record.updatedAt,
        label: record.label,
        status: record.status,
      );
    }
    return record;
  }
}

/// The label the street shows over one resident.
///
/// The host may attach the optional life expression fields to a record: `status`
/// (online|busy|away|offline) and `label` (a ≤32-character status tag such as
/// 「在家看书」). Offline/away is shown as 「离开」, never a fabricated place; a
/// present host label replaces the account name because it is her status, and a
/// record without life fields keeps the name the street already had.
String? street3dResidentLabel(WorldPresenceRecord record, {String? fallback}) {
  final status = record.status;
  if (status == WorldPresenceStatus.offline ||
      status == WorldPresenceStatus.away) {
    return '离开';
  }
  final label = record.label?.trim();
  if (label != null && label.isNotEmpty) return label;
  return fallback;
}

/// Where the street's villas and the residents' positions come from.
abstract interface class Street3DDataSource {
  Future<Street3DStreet> loadStreet();

  /// Everyone currently in [spaceIds], each resident once.
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds);
}

/// Optional online-only walk authority (v2.1 §5.4/§5.6).
///
/// The page only reports a bounded move intent when `hello-ack.config.walk` is
/// true; this source forwards it to the host and returns the host-authoritative
/// position for the page's `player` correction. Offline/cache sources do not
/// implement it, so the page keeps its local-only player.
abstract interface class Street3DWalkSource implements Street3DDataSource {
  bool get walkAvailable;

  /// 提交一次有界移动意图；[dx]/[dz] 是街区坐标下的方向（0–1），不是坐标。
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  });
}

/// v1.6 门与进入室内的在线能力。离线/cache 源不实现它。
abstract interface class Street3DDoorSource implements Street3DWalkSource {
  bool get doorAvailable;

  Future<WorldHomeEntry> enterHome({required String spaceId, String? doorId});

  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  });

  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  });
}

/// R3/W3 室内在线行走权威（可选能力）。
///
/// 与 [Street3DWalkSource] 分开：只有实现了本接口的在线源才接受室内移动意图
/// （页面 `input{indoor:true,cellId}`），因此既有测试 fake/离线源不需要改动。
/// 宿主仍是位置权威：提交的是有界方向（0–1）与当前 cellId，绝不提交坐标。
abstract interface class Street3DIndoorWalkSource
    implements Street3DDataSource {
  bool get indoorWalkAvailable;

  /// 提交一次室内移动意图；返回宿主权威 presence（含 cellId/location）。
  Future<WorldWalkSnapshot> indoorWalk({
    required String spaceId,
    required String? cellId,
    required double dx,
    required double dz,
    required int seq,
  });
}

/// R3/W3 室内首页推送能力：把 runtime 的 [HomeSyncController] 暴露给 3D 页。
///
/// 离线/缓存源没有宿主首页帧时不实现或返回 null，页面保持本地内景。
abstract interface class Street3DHomeSyncSource implements Street3DDataSource {
  HomeSyncController? get homeSync;
}

/// R3/W3 重连恢复：宿主关闭连接时会清空本设备的室内订阅。在线源实现本能力后，
/// 3D 页在 HomeSync 因断连/超时冻结时用 [resubscribeHome] 重新登记当前室内订阅
/// （带 afterSeq/epoch 续传），并把回执喂回控制器；离线/旧源不实现，保持冻结。
abstract interface class Street3DHomeResubscribeSource
    implements Street3DDataSource {
  bool get homeResubscribeAvailable;

  /// 重新订阅 [spaceId] 的室内首页帧（`POST .../home/subscribe`）。
  Future<WorldSubscriptionReceipt> resubscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  });
}

/// Optional online-only visit capability. Offline/cache sources deliberately do
/// not implement it, so the screen cannot invent a host-authoritative journey.
///
/// R3/W5：[location] 透传 `yard` 或 `indoor`（受邀入室）；[invitationToken]
/// 是受邀拜访时的一次性邀请凭证，由宿主校验，客户端不伪造。
abstract interface class Street3DVisitSource implements Street3DDataSource {
  bool get visitAvailable;

  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
    String location = 'yard',
    String? invitationToken,
  });

  Future<WorldJourney?> currentVisit();
}

/// R3/W5 固定交互动作（灯/坐/起/拿/放）在线能力。
///
/// 离线/缓存源不实现或返回 false：页面保持只读，绝不在本地假装占用/搬动。
/// 成功与带原因码的拒绝由 [WorldInteractReceipt] 统一表达；传输失败抛出。
abstract interface class Street3DInteractSource implements Street3DDataSource {
  bool get interactAvailable;

  Future<WorldInteractReceipt> interact({
    required String spaceId,
    required String commandId,
    required String action,
    required String objectId,
    String? slotId,
    int? expectedObjectRevision,
    int? layoutVersion,
    WorldInteractTarget? target,
  });

  /// claim 续租；[claimIds] 为 null 表示续租本人全部 claim 并返回清单。
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  });
}

/// R3/W5 启动恢复快照能力（`GET /world/spaces/{spaceId}/recovery`）。
///
/// 冷启动时先读本人恢复数据：有安全点则按宿主落位；被结算结束的拜访不得重入。
abstract interface class Street3DRecoverySource implements Street3DDataSource {
  bool get recoveryAvailable;

  Future<WorldSpaceRecovery> recovery({required String spaceId});
}

/// Optional online-only world push capability (v2.1 §5.6 多人实时动作同步).
///
/// 在线源把 runtime 的 [WorldSyncController] 暴露给 3D 页消费推送快照，并提供
/// watch 订阅与幂等动作上行。离线/缓存源不实现它，页面继续走 HTTP 轮询降级。
abstract interface class Street3DWorldSyncSource implements Street3DDataSource {
  WorldSyncController? get worldSync;

  /// 登记本连接关注的空间（≤13）；旧宿主 404/离线时静默回退轮询。
  Future<void> watchSpaces(List<String> spaceIds);

  /// 幂等离散动作上行（招手/坐/立/开关门/敲门/进房）。
  Future<WorldActionResult> sendAction({
    required String commandId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
  });
}

typedef _Owner = ({String id, String label, Street3DRelation relation});
typedef _Read = ({WorldSpaceLayout? layout, Object? error});

/// Reads the street from the host.
///
/// The host has no street listing: a villa's space id is its owner's account
/// id. The street is therefore the signed-in account, its own AIs and its
/// friends, in that order and at most [street3dMaxSpaces]. An owner who has
/// not saved a layout has no villa yet and is left out.
class HostStreet3DDataSource
    implements
        Street3DDataSource,
        Street3DVisitSource,
        Street3DWalkSource,
        Street3DDoorSource,
        Street3DIndoorWalkSource,
        Street3DHomeSyncSource,
        Street3DHomeResubscribeSource,
        Street3DInteractSource,
        Street3DRecoverySource {
  HostStreet3DDataSource({
    required this.selfId,
    required this.readLayout,
    required this.readPresence,
    this.readFriends,
    this.worldApi,
    this.ownAis = const <ShellOwnedAi>[],
    this.homeSync,
  });

  factory HostStreet3DDataSource.connected(
    HostConnection connection, {
    required String selfId,
    List<ShellOwnedAi> ownAis = const <ShellOwnedAi>[],
    HomeSyncController? homeSync,
  }) {
    final world = WorldApi(connection);
    return HostStreet3DDataSource(
      selfId: selfId,
      ownAis: ownAis,
      readLayout: world.layout,
      readPresence: world.presence,
      readFriends: FriendsApi(connection).list,
      worldApi: world,
      homeSync: homeSync,
    );
  }

  final String selfId;
  final List<ShellOwnedAi> ownAis;
  final Future<WorldSpaceLayout> Function(String spaceId) readLayout;
  final Future<List<WorldPresenceRecord>> Function(String spaceId) readPresence;
  final Future<List<FriendContact>> Function()? readFriends;
  final WorldApi? worldApi;

  /// R3/W3：runtime 注入的室内首页控制器；未注入时页面只用 enterHome 回执。
  @override
  final HomeSyncController? homeSync;

  @override
  bool get visitAvailable => worldApi != null;

  @override
  bool get walkAvailable => worldApi != null;

  @override
  bool get doorAvailable => worldApi != null;

  @override
  bool get indoorWalkAvailable => worldApi != null;

  @override
  bool get homeResubscribeAvailable => worldApi != null;

  @override
  bool get interactAvailable => worldApi != null;

  @override
  bool get recoveryAvailable => worldApi != null;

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
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host interact API unavailable');
    return api.interact(
      spaceId: spaceId,
      commandId: commandId,
      action: action,
      objectId: objectId,
      slotId: slotId,
      expectedObjectRevision: expectedObjectRevision,
      layoutVersion: layoutVersion,
      target: target,
    );
  }

  @override
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host interact heartbeat API unavailable');
    return api.interactHeartbeat(spaceId: spaceId, claimIds: claimIds);
  }

  @override
  Future<WorldSpaceRecovery> recovery({required String spaceId}) {
    final api = worldApi;
    if (api == null) throw StateError('host recovery API unavailable');
    return api.recovery(spaceId);
  }

  @override
  Future<WorldSubscriptionReceipt> resubscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host home resubscribe API unavailable');
    return api.subscribeHome(
      spaceId: spaceId,
      afterSeq: afterSeq,
      epoch: epoch,
    );
  }

  @override
  Future<WorldWalkSnapshot> indoorWalk({
    required String spaceId,
    required String? cellId,
    required double dx,
    required double dz,
    required int seq,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host indoor walk API unavailable');
    // 室内行走复用行走权威：spaceId 是家（路径参数），cellId 是当前房间，
    // 绝不把页面预测坐标当成权威位置上传。
    return api.walkSelf(
      spaceId: spaceId,
      dx: dx,
      dz: dz,
      cellId: cellId,
      location: 'indoor',
      seq: seq,
    );
  }

  @override
  Future<WorldHomeEntry> enterHome({required String spaceId, String? doorId}) {
    final api = worldApi;
    if (api == null) throw StateError('host door API unavailable');
    return api.enterHome(spaceId: spaceId, doorId: doorId);
  }

  @override
  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host door API unavailable');
    return api.interactDoor(spaceId: spaceId, doorId: doorId, open: open);
  }

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host door API unavailable');
    return api.roomChange(spaceId: spaceId, roomId: roomId, seq: seq);
  }

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host walk API unavailable');
    // 行走只发生在公共街区；室内场景是页面本地内景，不提交位置。
    return api.walkSelf(spaceId: 'street', dx: dx, dz: dz, seq: seq);
  }

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
    String location = 'yard',
    String? invitationToken,
  }) {
    final api = worldApi;
    if (api == null) throw StateError('host journey API unavailable');
    return api.startJourney(
      hostOwnerId: hostOwnerId,
      location: location,
      graph: graph,
      invitationToken: invitationToken,
    );
  }

  @override
  Future<WorldJourney?> currentVisit() {
    final api = worldApi;
    if (api == null) throw StateError('host journey API unavailable');
    return api.currentJourney();
  }

  @override
  Future<Street3DStreet> loadStreet() async {
    final owners = <_Owner>[
      (id: selfId, label: '我的别墅', relation: Street3DRelation.self),
    ];
    final people = <String, Street3DPerson>{
      selfId: const Street3DPerson('我', Street3DRole.self),
    };
    for (final ai in ownAis) {
      if (ai.disabled || people.containsKey(ai.accountId)) continue;
      owners.add((
        id: ai.accountId,
        label: ai.displayName,
        relation: Street3DRelation.ownAi,
      ));
      people[ai.accountId] = Street3DPerson(ai.displayName, Street3DRole.ownAi);
    }
    var friendsFailed = false;
    final readFriends = this.readFriends;
    if (readFriends != null) {
      try {
        for (final friend in await readFriends()) {
          if (friend.state != FriendState.friends ||
              people.containsKey(friend.accountId)) {
            continue;
          }
          owners.add((
            id: friend.accountId,
            label: friend.displayName,
            relation: Street3DRelation.friend,
          ));
          people[friend.accountId] = Street3DPerson(
            friend.displayName,
            Street3DRole.friend,
          );
        }
      } catch (_) {
        friendsFailed = true;
      }
    }
    final spaces = <Street3DSpace>[];
    var failed = 0;
    final failedIds = <String>{};
    Object? firstError;
    // Owners are read in order, in batches. An owner with no villa takes no
    // place, so the next owner's villa can have it; a villa that could not be
    // read keeps its place, so a host that is down is not asked for more.
    var next = 0;
    while (next < owners.length && spaces.length + failed < street3dMaxSpaces) {
      final batch = owners
          .skip(next)
          .take(street3dMaxSpaces - spaces.length - failed)
          .toList();
      next += batch.length;
      final reads = await Future.wait([
        for (final owner in batch) _read(owner.id),
      ]);
      for (var i = 0; i < batch.length; i++) {
        final (:layout, :error) = reads[i];
        if (layout != null) {
          // Consecutive slots, so the villas that exist stand side by side.
          spaces.add(
            Street3DSpace(
              layout: layout,
              slot: spaces.length,
              label: batch[i].label,
              relation: batch[i].relation,
            ),
          );
        } else if (error != null) {
          failed += 1;
          failedIds.add(batch[i].id);
          firstError ??= error;
        }
      }
    }
    // Nothing to draw and something failed: report it instead of an empty street.
    if (spaces.isEmpty && firstError != null) throw firstError;
    return Street3DStreet(
      spaces: spaces,
      people: people,
      failedSpaces: failed,
      failedSpaceIds: Set<String>.unmodifiable(failedIds),
      friendsFailed: friendsFailed,
    );
  }

  Future<_Read> _read(String spaceId) async {
    try {
      return (layout: await readLayout(spaceId), error: null);
    } on HostRequestException catch (error) {
      // notFound: this owner has not saved a layout, so there is no villa yet.
      if (error.failure.code == FailureCode.notFound) {
        return (layout: null, error: null);
      }
      return (layout: null, error: error);
    } catch (error) {
      return (layout: null, error: error);
    }
  }

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async {
    final requested = <String>{...spaceIds, 'street'};
    // v2.1 降级路径：一次批量读取（旧宿主 404 时回退逐空间，行为不变）。
    final api = worldApi;
    if (api != null) {
      try {
        return _dedupe(await api.presenceBatch(requested.toList()));
      } on HostRequestException {
        // Old host without the batch route: fall through to per-space reads.
      }
    }
    final lists = await Future.wait([
      for (final id in requested) _positions(id),
    ]);
    return _dedupe([for (final list in lists) ...list]);
  }

  /// 同一居民只保留第一条（空间顺序：spaceIds 然后 street）。
  static List<WorldPresenceRecord> _dedupe(
    Iterable<WorldPresenceRecord> records,
  ) {
    final seen = <String>{};
    return [
      for (final record in records)
        if (seen.add(record.residentId)) record,
    ];
  }

  Future<List<WorldPresenceRecord>> _positions(String spaceId) async {
    try {
      return await readPresence(spaceId);
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) {
        return const <WorldPresenceRecord>[];
      }
      rethrow;
    }
  }
}
