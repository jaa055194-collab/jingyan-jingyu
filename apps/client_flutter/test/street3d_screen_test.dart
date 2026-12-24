import 'dart:async';
import 'dart:io'
    show
        ContentType,
        Directory,
        File,
        HttpHeaders,
        HttpOverrides,
        HttpServer,
        HttpStatus,
        InternetAddress,
        PathAccessException,
        Platform,
        Socket;
import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/world/public_vrm_service.dart';

import 'public_vrm_service_test.dart' show FakePublicHost;

import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_quality.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/features/world/street3d_telemetry.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 11, 26);
const _down = HostRequestException(Failure(FailureCode.unavailable, 'down'));
const _hello = <String, Object?>{
  'v': '1.0',
  'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

Street3DStreet _street({
  bool empty = false,
  bool offline = false,
  DateTime? cachedAt,
  bool pendingVillaSync = false,
  String? syncNotice,
  int version = 1,
  bool furnished = false,
  bool includeFriend = false,
}) => Street3DStreet(
  spaces: [
    if (!empty)
      Street3DSpace(
        layout: WorldSpaceLayout(
          spaceId: 'alice',
          version: version,
          style: 'seaside',
          mainColor: '#4f8fbf',
          rooms: furnished
              ? [
                  const WorldRoomLayout(
                    roomId: 'living',
                    name: '客厅',
                    furniture: [
                      WorldFurniturePlacement(
                        itemId: 'sofa',
                        assetId: 'preset:sofa',
                        x: 0,
                        y: 0,
                        z: 0,
                        rotation: 0,
                      ),
                    ],
                  ),
                ]
              : const [],
          updatedAt: _now,
        ),
        slot: 0,
        label: '我的别墅',
        relation: Street3DRelation.self,
      ),
    if (includeFriend)
      Street3DSpace(
        layout: WorldSpaceLayout(
          spaceId: 'bob',
          version: 1,
          style: 'forest',
          mainColor: null,
          rooms: const [],
          updatedAt: _now,
        ),
        slot: 1,
        label: '阿青',
        relation: Street3DRelation.friend,
      ),
  ],
  people: {
    'alice': const Street3DPerson('我', Street3DRole.self),
    if (includeFriend) 'bob': const Street3DPerson('阿青', Street3DRole.friend),
  },
  offline: offline,
  cachedAt: cachedAt,
  pendingVillaSync: pendingVillaSync,
  syncNotice: syncNotice,
);

WorldPresenceRecord _record(String id) => WorldPresenceRecord(
  residentId: id,
  spaceId: 'alice',
  x: 1,
  y: 0,
  z: -3,
  motion: 'walk',
  updatedAt: _now,
);

class _Source implements Street3DDataSource {
  _Source(this.street, {this.records = const []});

  Street3DStreet street;
  List<WorldPresenceRecord> records;
  Object? loadError;
  Object? presenceError;
  Completer<List<WorldPresenceRecord>>? presenceGate;
  var loads = 0;
  var presenceCalls = 0;

  @override
  Future<Street3DStreet> loadStreet() async {
    loads += 1;
    final error = loadError;
    if (error != null) throw error;
    return street;
  }

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async {
    presenceCalls += 1;
    final gate = presenceGate;
    if (gate != null) await gate.future;
    final error = presenceError;
    if (error != null) throw error;
    return records;
  }
}

class _VisitSource extends _Source implements Street3DVisitSource {
  _VisitSource(super.street);

  String? hostOwnerId;
  Map<String, Object?>? graph;
  String? location;
  String? invitationToken;
  WorldJourney journey = WorldJourney(
    journeyId: 'j1',
    residentId: 'alice',
    hostOwnerId: 'bob',
    location: 'yard',
    status: 'en_route',
    updatedAt: _now,
  );

  @override
  bool get visitAvailable => true;

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
    String location = 'yard',
    String? invitationToken,
  }) async {
    this.hostOwnerId = hostOwnerId;
    this.graph = graph;
    this.location = location;
    this.invitationToken = invitationToken;
    return journey;
  }

  @override
  Future<WorldJourney?> currentVisit() async => journey;
}

/// Online walk source: records intents and answers with a host position.
class _WalkSource extends _Source implements Street3DWalkSource {
  _WalkSource(super.street);

  var calls = 0;
  final intents = <(double, double, int)>[];
  Completer<WorldWalkSnapshot>? gate;
  Object? walkError;

  @override
  bool get walkAvailable => true;

  @override
  Future<WorldWalkSnapshot> walk({
    required double dx,
    required double dz,
    required int seq,
  }) async {
    calls += 1;
    intents.add((dx, dz, seq));
    final gate = this.gate;
    if (gate != null) await gate.future;
    final error = walkError;
    if (error != null) throw error;
    return WorldWalkSnapshot(
      seq: seq,
      record: WorldPresenceRecord(
        residentId: 'alice',
        spaceId: 'street',
        x: 0.5,
        y: 0,
        z: -1,
        motion: 'walk',
        updatedAt: _now,
        yaw: 1.57,
      ),
    );
  }
}

/// v1.6 online door source: returns a real layout and host door states.
class _DoorSource extends _WalkSource implements Street3DDoorSource {
  _DoorSource(super.street)
    : homeLayout = WorldSpaceLayout(
        spaceId: 'alice',
        version: 1,
        style: 'modern',
        mainColor: null,
        rooms: [
          const WorldRoomLayout(
            roomId: 'living',
            name: '客厅',
            furniture: [
              WorldFurniturePlacement(
                itemId: 'sofa',
                assetId: 'preset:sofa',
                x: 0,
                y: 0,
                z: 0,
                rotation: 0,
              ),
            ],
          ),
          const WorldRoomLayout(roomId: 'bedroom', name: '卧室', furniture: []),
        ],
        updatedAt: _now,
      );

  final WorldSpaceLayout homeLayout;
  final enters = <(String, String)>[];
  final doors = <(String, String, bool?)>[];
  final rooms = <(String, String, int)>[];

  /// Optional canned door reply (used to simulate stale host echoes).
  WorldDoorState? doorReply;

  /// Optional room-change failure (403 door_closed / 400 room_not_adjacent…).
  Object? roomChangeError;

  /// Number of upcoming roomChange calls the host rate-limits with 429.
  int roomChangeRateLimits = 0;

  @override
  bool get doorAvailable => true;

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    enters.add((spaceId, doorId ?? 'front'));
    return WorldHomeEntry(
      layout: homeLayout,
      positions: const [],
      doors: const [],
    );
  }

  @override
  Future<WorldDoorState> doorInteract({
    required String spaceId,
    required String doorId,
    bool? open,
  }) async {
    doors.add((spaceId, doorId, open));
    return doorReply ??
        WorldDoorState(
          doorId: doorId,
          state: open ?? true ? 'open' : 'closed',
          revision: 1,
        );
  }

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) async {
    rooms.add((spaceId, roomId, seq));
    if (roomChangeRateLimits > 0) {
      roomChangeRateLimits -= 1;
      throw const HostRequestException(
        Failure(FailureCode.rateLimited, 'walk intent too soon'),
      );
    }
    final error = roomChangeError;
    if (error != null) throw error;
    return WorldWalkSnapshot(
      seq: seq,
      record: WorldPresenceRecord(
        residentId: 'alice',
        spaceId: spaceId,
        x: 0,
        y: 0,
        z: 0,
        motion: 'idle',
        updatedAt: _now,
        location: 'indoor',
        cellId: roomId,
      ),
    );
  }
}

/// W3 online home source: runtime home sync + host-authoritative indoor walk.
class _HomeSyncSource extends _DoorSource
    implements Street3DIndoorWalkSource, Street3DHomeSyncSource {
  _HomeSyncSource(super.street);

  @override
  final HomeSyncController homeSync = HomeSyncController();

  final indoorIntents = <(String, String?, double, double, int)>[];
  Completer<void>? indoorGate;
  Object? indoorError;
  List<WorldDoorState> entryDoors = const [];
  List<WorldPresenceRecord> entryPositions = const [];
  String? entryEpoch;
  int? entrySeq;

  /// Host-side seq watermark bump: response seq = intent seq + this value.
  int indoorSeqBump = 0;

  @override
  bool get indoorWalkAvailable => true;

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    enters.add((spaceId, doorId ?? 'front'));
    return WorldHomeEntry(
      layout: homeLayout,
      positions: entryPositions,
      doors: entryDoors,
      epoch: entryEpoch,
      seq: entrySeq,
    );
  }

  @override
  Future<WorldWalkSnapshot> indoorWalk({
    required String spaceId,
    required String? cellId,
    required double dx,
    required double dz,
    required int seq,
  }) async {
    indoorIntents.add((spaceId, cellId, dx, dz, seq));
    final gate = indoorGate;
    if (gate != null) await gate.future;
    final error = indoorError;
    if (error != null) throw error;
    return WorldWalkSnapshot(
      seq: seq + indoorSeqBump,
      record: WorldPresenceRecord(
        residentId: 'alice',
        spaceId: spaceId,
        x: 1.25,
        y: 0,
        z: -0.75,
        motion: 'walk',
        updatedAt: _now,
        location: 'indoor',
        cellId: cellId ?? 'living',
        yaw: 0.5,
      ),
    );
  }
}

/// W3 reconnect recovery: re-subscribes the current home with afterSeq/epoch.
class _ResubscribeSource extends _HomeSyncSource
    implements Street3DHomeResubscribeSource {
  _ResubscribeSource(super.street);

  final resubscribeCalls = <(String, int?, String?)>[];
  int resubscribeFailures = 0;
  bool resubscribePushesSnapshot = true;

  @override
  bool get homeResubscribeAvailable => true;

  @override
  Future<WorldSubscriptionReceipt> resubscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async {
    resubscribeCalls.add((spaceId, afterSeq, epoch));
    if (resubscribeCalls.length <= resubscribeFailures) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'down'),
      );
    }
    final prev = homeSync.stateFor(spaceId);
    final nextEpoch = epoch ?? prev?.epoch ?? 'ep1';
    final nextSeq = (prev?.seq ?? afterSeq ?? 0) + 1;
    if (resubscribePushesSnapshot) {
      // Like the host: push the initial snapshot, then return the receipt.
      homeSync.acceptSnapshot(
        _homeSnapshot(spaceId: spaceId, epoch: nextEpoch, seq: nextSeq),
      );
    }
    return WorldSubscriptionReceipt.fromJson({
      'spaceId': spaceId,
      'epoch': nextEpoch,
      'seq': nextSeq,
      'tServer': 1000 + nextSeq,
      'full': true,
      'reset': false,
      'replayed': 0,
      'gap': false,
      'frozen': false,
    });
  }
}

WorldSpaceLayout _bobLayout() => WorldSpaceLayout(
  spaceId: 'bob',
  version: 1,
  style: 'forest',
  mainColor: null,
  rooms: const [
    WorldRoomLayout(roomId: 'living', name: '客厅', furniture: []),
    WorldRoomLayout(roomId: 'hall', name: '玄关', furniture: []),
  ],
  updatedAt: _now,
);

WorldSpaceRecovery _recovery({
  String spaceId = 'bob',
  String viewerId = 'alice',
  int generation = 0,
  int layoutVersion = 1,
  List<String> endedVisitIds = const [],
  String? selfSpace,
  double x = 10.5,
  double z = -6.0,
  String? cellId,
  String? location,
  bool restarted = false,
}) => WorldSpaceRecovery(
  spaceId: spaceId,
  epoch: 'ep1',
  generation: generation,
  recoveredAt: _now,
  restarted: restarted,
  self: WorldRecoverySelf(
    residentId: viewerId,
    spaceId: selfSpace ?? spaceId,
    x: x,
    y: 0,
    z: z,
    motion: 'idle',
    roomId: cellId,
    cellId: cellId,
    location: location ?? 'indoor',
  ),
  endedVisitIds: endedVisitIds,
  journeys: const [],
  layoutVersion: layoutVersion,
);

/// R3/W5 source: online interaction, heartbeat and recovery, plus visits.
class _InteractSource extends _HomeSyncSource
    implements
        Street3DInteractSource,
        Street3DRecoverySource,
        Street3DVisitSource {
  _InteractSource(super.street);

  final interactCalls = <Map<String, Object?>>[];
  final heartbeatCalls = <List<String>?>[];
  final recoveryCalls = <String>[];
  final visitCalls = <(String, String, String?)>[];
  WorldJourney? journeyValue;

  Completer<void>? interactGate;
  Object? interactError;
  WorldInteractReceipt Function(Map<String, Object?> call)? interactReply;
  WorldInteractHeartbeat heartbeatReply = const WorldInteractHeartbeat(
    claims: <WorldInteractClaim>[],
    layoutVersion: 1,
  );
  WorldSpaceRecovery? recoveryValue;
  Object? recoveryError;

  List<WorldObjectState> entryObjects = const [];
  int? entryLayoutVersion;
  int? entryGeneration;
  Object? enterError;
  WorldSpaceLayout? guestLayout;
  List<WorldPresenceRecord> guestPositions = const [];

  @override
  bool get interactAvailable => true;

  @override
  bool get recoveryAvailable => true;

  @override
  bool get visitAvailable => true;

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    enters.add((spaceId, doorId ?? 'front'));
    final error = enterError;
    if (error != null) throw error;
    final guest = spaceId == 'bob' && guestLayout != null;
    return WorldHomeEntry(
      layout: guest ? guestLayout! : homeLayout,
      positions: guest ? guestPositions : entryPositions,
      doors: entryDoors,
      epoch: entryEpoch,
      seq: entrySeq,
      objects: entryObjects,
      layoutVersion: entryLayoutVersion,
      generation: entryGeneration,
    );
  }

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
  }) async {
    final call = <String, Object?>{
      'spaceId': spaceId,
      'commandId': commandId,
      'action': action,
      'objectId': objectId,
      'slotId': slotId,
      'expectedObjectRevision': expectedObjectRevision,
      'layoutVersion': layoutVersion,
      'target': target?.toJson(),
    };
    interactCalls.add(call);
    final gate = interactGate;
    if (gate != null) await gate.future;
    final error = interactError;
    if (error != null) throw error;
    final reply = interactReply;
    if (reply != null) return reply(call);
    return WorldInteractReceipt(
      commandId: commandId,
      action: action,
      objectId: objectId,
      completed: true,
      state: switch (action) {
        'light.toggle' => 'on',
        'seat.sit' => 'occupied',
        'seat.stand' => 'available',
        'item.pick' => 'held',
        _ => 'placed',
      },
      objectRevision: 2,
      layoutVersion: layoutVersion ?? 1,
      claimId: action == 'seat.sit'
          ? 'claim-seat-1'
          : (action == 'item.pick' ? 'claim-item-1' : null),
      landing: action == 'seat.sit'
          ? const WorldInteractLanding(roomId: 'living', x: 1, z: 2, yaw: 0.5)
          : null,
    );
  }

  @override
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) async {
    heartbeatCalls.add(claimIds);
    return heartbeatReply;
  }

  @override
  Future<WorldSpaceRecovery> recovery({required String spaceId}) async {
    recoveryCalls.add(spaceId);
    final error = recoveryError;
    if (error != null) throw error;
    return recoveryValue ?? _recovery(spaceId: spaceId);
  }

  @override
  Future<WorldJourney> startVisit({
    required String hostOwnerId,
    required Map<String, Object?> graph,
    String location = 'yard',
    String? invitationToken,
  }) async {
    visitCalls.add((hostOwnerId, location, invitationToken));
    return journeyValue ??
        WorldJourney(
          journeyId: 'j1',
          residentId: 'alice',
          hostOwnerId: hostOwnerId,
          location: location,
          status: 'en_route',
          updatedAt: _now,
        );
  }

  @override
  Future<WorldJourney?> currentVisit() async => journeyValue;
}

Map<String, Object?> _homeResident(
  String id, {
  double x = 1,
  double z = -1,
  String? cellId,
}) => {
  'residentId': id,
  'spaceId': 'alice',
  'position': {'x': x, 'y': 0.0, 'z': z},
  'motion': 'idle',
  'updatedAt': _now.toIso8601String(),
  'location': 'indoor',
  'cellId': ?cellId,
};

Map<String, Object?> _homeSnapshot({
  int seq = 1,
  String epoch = 'ep1',
  String spaceId = 'alice',
  List<Map<String, Object?>> residents = const [],
  List<Map<String, Object?>> doors = const [],
  bool revoked = false,
  bool frozen = false,
  int? frozenSince,
  String? reason,
  List<Map<String, Object?>>? objects,
  int? generation,
}) => {
  'spaceId': spaceId,
  'epoch': epoch,
  'seq': seq,
  'tServer': 1000 + seq,
  'full': true,
  'home': true,
  'residents': residents,
  'doors': doors,
  'objects': ?objects,
  'generation': ?generation,
  if (frozen) 'frozen': true,
  'frozenSince': ?frozenSince,
  if (revoked) 'revoked': true,
  'reason': ?reason,
};

/// Stands in for the WebView: records what the screen sends and lets a test
/// speak for the page.
class _EmptyHomePersistence implements ClientPersistence {
  var reads = 0;
  var writes = 0;

  @override
  Future<Map<String, Object?>?> read() async {
    reads += 1;
    return null;
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    writes += 1;
  }
}

class _DelayedChunks extends FakePublicHost {
  final started = Completer<void>();
  final aborted = Completer<void>();
  final release = Completer<void>();
  final indexes = <int>[];
  VrmDownloadFailure? delayedFailure;
  int delayIndex = 0;
  PublicVrmRef? armedRef;
  bool explicitArm = false;
  final requestLog = <String>[];

  void armLateFinal(PublicVrmRef ref) {
    armedRef = ref;
  }

  @override
  Future<VrmDownloadChunk> downloadChunk({
    required PublicVrmRef ref,
    required int index,
    VrmDownloadCancellation? cancellation,
  }) async {
    indexes.add(index);
    final response = await super.downloadChunk(ref: ref, index: index);
    final armed = armedRef;
    final matchesArmedRef =
        armed != null &&
        armed.ownerId == ref.ownerId &&
        armed.assetId == ref.assetId &&
        armed.sha256 == ref.sha256 &&
        armed.sizeBytes == ref.sizeBytes;
    final shouldDelay = explicitArm
        ? matchesArmedRef && index == delayIndex && !started.isCompleted
        : index == delayIndex && !started.isCompleted;
    requestLog.add(
      '${ref.ownerId}/${ref.assetId}/$index/${shouldDelay ? 'held' : 'release'}',
    );
    if (shouldDelay) {
      cancellation!.addAbortListener(() => aborted.complete());
      started.complete();
      // Deliver even after cancellation to exercise a late transport callback.
      await release.future;
      final failure = delayedFailure;
      if (failure != null) throw VrmDownloadException(failure);
    }
    return response;
  }
}

class _CountingVrmService extends PublicVrmService {
  _CountingVrmService({
    required super.accountId,
    required super.api,
    required super.cacheDir,
  });
  int resolves = 0;
  final Map<String, int> resolvesByOwner = <String, int>{};
  final Map<String, int> tokensByOwner = <String, int>{};
  final Map<String, int> inFlightByOwner = <String, int>{};

  @override
  Future<PublicVrmResolution> resolveFriend(
    PublicVrmRef ref, {
    VrmDownloadCancellation? cancellation,
    void Function(VrmDownloadProgress progress)? onProgress,
  }) {
    resolves++;
    resolvesByOwner[ref.ownerId] = (resolvesByOwner[ref.ownerId] ?? 0) + 1;
    if (cancellation != null) {
      tokensByOwner[ref.ownerId] = (tokensByOwner[ref.ownerId] ?? 0) + 1;
    }
    inFlightByOwner[ref.ownerId] = (inFlightByOwner[ref.ownerId] ?? 0) + 1;
    return super
        .resolveFriend(ref, cancellation: cancellation, onProgress: onProgress)
        .whenComplete(() {
          final remaining = (inFlightByOwner[ref.ownerId] ?? 1) - 1;
          if (remaining == 0) {
            inFlightByOwner.remove(ref.ownerId);
          } else {
            inFlightByOwner[ref.ownerId] = remaining;
          }
        });
  }
}

/// Holds a real route-confirmed grant at the service boundary so tests can
/// interleave revocation, pause, and native surface replacement before release.
class _GrantGateService extends PublicVrmService {
  _GrantGateService({
    required super.accountId,
    required super.api,
    required super.cacheDir,
  });

  final grantStarted = Completer<void>();
  final releaseGrant = Completer<void>();

  @override
  Future<int> confirmHostGrant(
    String ownerId, {
    int? expectedAuthorizationGeneration,
  }) async {
    if (!grantStarted.isCompleted) grantStarted.complete();
    await releaseGrant.future;
    return super.confirmHostGrant(
      ownerId,
      expectedAuthorizationGeneration: expectedAuthorizationGeneration,
    );
  }
}

/// Host that can fail per owner independently, and counts chunk requests per
/// owner. Used to prove that other residents' updates never reset a blocked
/// owner's budget or re-token it.
class _PerOwnerHost extends FakePublicHost {
  final Set<String> failOwners = <String>{};

  /// Owners the host refuses (not-friend): the chunk route returns not found and
  /// the legacy asset route returns null.
  final Set<String> denyOwners = <String>{};
  final Map<String, int> chunkRequestsByOwner = <String, int>{};

  @override
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref}) async {
    if (denyOwners.contains(ref.ownerId)) return null;
    return super.downloadAsset(ref: ref);
  }

  @override
  Future<VrmDownloadChunk> downloadChunk({
    required PublicVrmRef ref,
    required int index,
    VrmDownloadCancellation? cancellation,
  }) {
    chunkRequestsByOwner[ref.ownerId] =
        (chunkRequestsByOwner[ref.ownerId] ?? 0) + 1;
    if (denyOwners.contains(ref.ownerId)) {
      throw const VrmDownloadException(VrmDownloadFailure.notFound);
    }
    if (failOwners.contains(ref.ownerId)) {
      throw const VrmDownloadException(VrmDownloadFailure.network);
    }
    return super.downloadChunk(
      ref: ref,
      index: index,
      cancellation: cancellation,
    );
  }
}

class _RoomSurface extends _Surface implements RoomFileSurface {
  Map<String, String> registered = {};
  @override
  Future<void> roomFiles(Map<String, String> files) async {
    registered = files;
  }
}

/// Builds a real loopback [HttpClient] instead of flutter_test's 400 mock.
class _RealHttpOverrides extends HttpOverrides {}

class _ControlledRoomSurface extends _RoomSurface {
  int clearCalls = 0;
  int registrationCalls = 0;
  int registrationFailures = 0;
  Completer<void>? nextClearGate;
  Object? nextClearError;
  Completer<void>? pendingClear;
  Completer<void>? nextRegistrationGate;
  Object? nextRegistrationError;
  Completer<void>? pendingRegistration;
  bool releaseRegistrationOnPresence = false;

  @override
  Future<void> send(String json) {
    final result = super.send(json);
    if (releaseRegistrationOnPresence) {
      final message = jsonDecode(json) as Map<String, Object?>;
      if (message['type'] == 'home-presence') {
        releaseRegistrationOnPresence = false;
        final gate = pendingRegistration;
        if (gate != null && !gate.isCompleted) gate.complete();
      }
    }
    return result;
  }

  @override
  Future<void> roomFiles(Map<String, String> files) async {
    if (files.isEmpty) {
      clearCalls++;
      final gate = nextClearGate;
      final error = nextClearError;
      nextClearGate = null;
      nextClearError = null;
      pendingClear = gate;
      if (gate != null) await gate.future;
      if (error != null) throw error;
    } else {
      registrationCalls++;
      final gate = nextRegistrationGate;
      nextRegistrationGate = null;
      pendingRegistration = gate;
      if (gate != null) await gate.future;
      final error = nextRegistrationError;
      if (error != null) {
        registrationFailures++;
        throw error;
      }
    }
    registered = files;
  }
}

class _Surface implements Street3DSurface {
  // Synchronous, so a test's page message is handled before its next pump.
  final _page = StreamController<String>.broadcast(sync: true);
  final failuresIn = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];
  var pauses = 0;
  var resumes = 0;
  var disposed = false;

  @override
  Stream<String> get messages => _page.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => failuresIn.stream;

  @override
  Future<void> send(String json) async {
    sent.add(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<void> pause() async {
    pauses += 1;
  }

  @override
  Future<void> resume() async {
    resumes += 1;
  }

  @override
  void dispose() {
    disposed = true;
  }

  List<String> get types => [for (final m in sent) m['type'] as String];

  List<Map<String, Object?>> payloads(String type) => [
    for (final m in sent)
      if (m['type'] == type) m['payload'] as Map<String, Object?>,
  ];

  void say(String type, Map<String, Object?> payload) => _page.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1764115200000, 'payload': payload}),
  );
}

class _View extends StatefulWidget {
  const _View(this.onCreated, this.make);

  final ValueChanged<Street3DSurface> onCreated;
  final _Surface Function() make;

  @override
  State<_View> createState() => _ViewState();
}

class _ViewState extends State<_View> {
  @override
  void initState() {
    super.initState();
    final surface = widget.make();
    // Like a platform view, the surface exists only after the first frame.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.onCreated(surface),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _Harness {
  _Harness(
    this.source, {
    this.publicVrm,
    this.hostFriendState,
    this.roomSurface,
    this.roomSurfaceFactory,
    this.android = true,
    this.homeRepository,
    this.quality = street3dDefaultQuality,
    this.captureStats = false,
    this.telemetry,
  });

  final _Source? source;
  final PublicVrmService? publicVrm;
  final Future<FriendState> Function(String id)? hostFriendState;
  final _RoomSurface? roomSurface;
  final _RoomSurface Function()? roomSurfaceFactory;
  final bool android;
  final OfflineHomeRepository? homeRepository;
  final Street3DQuality quality;
  final bool captureStats;
  final Street3DTelemetryController? telemetry;
  final surfaces = <_Surface>[];

  Widget app() => MaterialApp(
    home: Street3DScreen(
      source: source,
      publicVrm: publicVrm,
      hostFriendState: hostFriendState,
      homeRepository: homeRepository,
      quality: quality,
      captureStats: captureStats,
      telemetry: telemetry,
      surfaceBuilder: android
          ? (context, onCreated) => _View(onCreated, () {
              final surface = publicVrm == null
                  ? _Surface()
                  : roomSurfaceFactory?.call() ?? roomSurface ?? _RoomSurface();
              surfaces.add(surface);
              return surface;
            })
          : null,
    ),
  );

  Future<_Surface> open(WidgetTester tester) async {
    await tester.pumpWidget(app());
    await tester.pump();
    return surfaces.last;
  }

  Future<_Surface> connect(WidgetTester tester) async {
    final page = await open(tester);
    page.say('hello', _hello);
    await tester.pump();
    return page;
  }
}

void main() {
  testWidgets(
    'a page that says hello gets hello-ack, the layout and positions',
    (tester) async {
      final source = _Source(
        _street(),
        records: [_record('alice'), _record('bob')],
      );
      final h = _Harness(source);
      final page = await h.open(tester);
      expect(page.sent, isEmpty);
      expect(find.byKey(const Key('street3d-loading')), findsOneWidget);

      page.say('hello', _hello);
      await tester.pump();
      expect(page.types, ['hello-ack', 'layout', 'presence']);
      final spaces = page.payloads('layout').single['spaces'] as List;
      expect((spaces.single as Map)['label'], '我的别墅');
      final residents = page.payloads('presence').single['residents'] as List;
      expect((residents[0] as Map)['role'], 'self');
      expect((residents[1] as Map)['role'] ?? 'other', 'other');

      page.say('ready', {'restored': false, 'spaces': 1, 'residents': 2});
      await tester.pump();
      expect(find.byKey(const Key('street3d-loading')), findsNothing);

      await tester.pump(const Duration(milliseconds: 500));
      final times = [for (final p in page.payloads('presence')) p['t'] as num];
      expect(times, hasLength(2));
      expect(times[1], greaterThan(times[0]));

      await tester.pumpWidget(const SizedBox());
      expect(page.disposed, isTrue);
    },
  );

  testWidgets('positions are read only while the app is in the foreground', (
    tester,
  ) async {
    final source = _Source(_street(), records: [_record('alice')]);
    final page = await _Harness(source).connect(tester);
    expect(source.presenceCalls, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 2));
    expect(source.presenceCalls, 1);
    expect(page.types.last, 'pause');
    expect(page.pauses, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(page.resumes, 1);
    expect(page.types, containsAllInOrder(['pause', 'resume', 'presence']));
    expect(source.presenceCalls, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a resident asks the page to follow it', (tester) async {
    final page = await _Harness(_Source(_street())).connect(tester);
    page.say('tap', {'kind': 'resident', 'id': 'bob', 'spaceId': 'alice'});
    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    expect(page.payloads('focus'), [
      {'kind': 'resident', 'id': 'bob'},
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a friend villa offers a yard visit', (tester) async {
    final page = await _Harness(_Source(_street(includeFriend: true)))
        .connect(tester);

    page.say('tap', {'kind': 'villa', 'id': 'bob'});
    await tester.pump();

    expect(find.text('拜访 阿青'), findsOneWidget);
    expect(find.byKey(const Key('street3d-start-visit')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('yard visit exports the street graph and starts on the host', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final source = _VisitSource(_street(includeFriend: true));
    final page = await _Harness(source).connect(tester);
    page.say('tap', {'kind': 'villa', 'id': 'bob'});
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    final start = tester
        .widget<FilledButton>(find.byKey(const Key('street3d-start-visit')))
        .onPressed;
    expect(start, isNotNull);
    start!.call();
    await tester.pump();

    expect(source.hostOwnerId, 'bob');
    expect(source.graph?['nodes'], isA<List<Object?>>());
    expect(source.graph?['edges'], isA<List<Object?>>());
    expect(find.textContaining('正在前往 阿青'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a crashed WebView explains itself and retry opens a new page', (
    tester,
  ) async {
    final source = _Source(_street());
    final h = _Harness(source);
    final page = await h.connect(tester);
    page.failuresIn.add(
      const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
    );
    await tester.pump();
    expect(find.text('3D 画面意外停止'), findsOneWidget);
    expect(page.disposed, isTrue);

    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(h.surfaces, hasLength(2));
    final again = h.surfaces.last..say('hello', _hello);
    await tester.pump();
    expect(again.types.take(2), ['hello-ack', 'layout']);
    expect(source.loads, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('fatal page errors say what happened; only some can be retried', (
    tester,
  ) async {
    final page = await _Harness(_Source(_street())).connect(tester);
    page.say('error', {'code': 'internal', 'message': 'boom', 'fatal': true});
    await tester.pump();
    expect(find.text('3D 街区出错了'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // Without WebGL the page reports the error instead of saying hello.
    final noGl = await _Harness(_Source(_street())).open(tester);
    noGl.say('error', {
      'code': 'webgl_unavailable',
      'message': 'no context',
      'fatal': true,
    });
    await tester.pump();
    expect(find.text('这台设备不能显示 3D 画面'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a page of another major version gets no hello-ack, only the notice',
    (tester) async {
      final page = await _Harness(_Source(_street())).open(tester);
      page.say('hello', {..._hello, 'v': '2.0'});
      await tester.pump();
      expect(page.sent, isEmpty);
      expect(page.disposed, isTrue);
      expect(find.text('3D 页面和应用版本不一致'), findsOneWidget);
      expect(find.byKey(const Key('street3d-retry')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a street that cannot be read can be retried', (tester) async {
    final source = _Source(_street())..loadError = _down;
    await _Harness(source).open(tester);
    expect(find.text('暂时连不上宿主'), findsOneWidget);

    source.loadError = null;
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(source.loads, 2);
    expect(find.byKey(const Key('street3d-problem')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'an empty street explains how villas appear and reads no positions',
    (tester) async {
      final source = _Source(_street(empty: true));
      final page = await _Harness(source).connect(tester);
      expect(page.types, ['hello-ack', 'layout']);
      expect(source.presenceCalls, 0);
      expect(find.textContaining('街区里还没有别墅'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'positions that keep failing show a notice until they come back',
    (tester) async {
      final source = _Source(_street(), records: [_record('alice')])
        ..presenceError = _down;
      await _Harness(source).connect(tester);
      expect(find.byKey(const Key('street3d-banner')), findsNothing);

      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.textContaining('暂时读不到居民的位置'), findsOneWidget);

      source.presenceError = null;
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const Key('street3d-banner')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'an offline street shows the encrypted-cache banner and stops polling',
    (tester) async {
      final source = _Source(
        _street(
          offline: true,
          cachedAt: DateTime.utc(2026, 11, 30, 3, 25),
          pendingVillaSync: true,
        ),
        records: [_record('alice')],
      );
      final page = await _Harness(source).connect(tester);
      expect(find.textContaining('离线：显示本机加密缓存'), findsOneWidget);
      expect(find.textContaining('居民位置已冻结'), findsOneWidget);
      expect(find.textContaining('你的别墅改动待联网同步'), findsOneWidget);
      // The first cached presence frame is still sent, but no 500ms polling.
      expect(source.presenceCalls, 1);
      expect(page.types, contains('presence'));
      await tester.pump(const Duration(seconds: 2));
      expect(source.presenceCalls, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('an offline street shows the sync notice from the world layer', (
    tester,
  ) async {
    final source = _Source(_street(offline: true, syncNotice: '别墅布局同步冲突，稍后重试'));
    await _Harness(source).connect(tester);
    expect(find.textContaining('别墅布局同步冲突'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('layout versions strictly increase when the street is re-sent', (
    tester,
  ) async {
    final source = _Source(_street(version: 1));
    final page = await _Harness(source).open(tester);
    page.say('hello', _hello);
    await tester.pump();
    List<num> versions() => [
      for (final payload in page.payloads('layout'))
        ((payload['spaces'] as List).single as Map)['version'] as num,
    ];
    expect(versions(), [1]);

    // First edit: a local draft on top of host version 1.
    source.street = _street(version: 2);
    page.say('hello', _hello);
    await tester.pump();
    expect(versions(), [1, 2]);

    // Second edit whose draft version is still host+1: the page must still
    // rebuild, so the sent version has to grow again.
    source.street = _street(version: 2);
    page.say('hello', _hello);
    await tester.pump();
    expect(versions(), [1, 2, 3]);
    expect(versions()[2], greaterThan(versions()[1]));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an empty offline cache explains how to get one', (tester) async {
    final source = _Source(_street())
      ..loadError = const HostRequestException(
        Failure(
          FailureCode.unavailable,
          'cache empty',
          details: {'offlineCacheEmpty': true},
        ),
      );
    await _Harness(source).open(tester);
    expect(find.text('本机还没有街区缓存'), findsOneWidget);
    expect(find.text('没有连接宿主'), findsNothing);
    expect(find.textContaining('编辑自己的别墅'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('retry on a cached street reloads it so it can go live', (
    tester,
  ) async {
    final source = _Source(_street(offline: true));
    final h = _Harness(source);
    final page = await h.connect(tester);
    expect(source.loads, 1);
    source.street = _street();
    page.failuresIn.add(
      const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('street3d-retry')));
    await tester.pump();
    await tester.pump();
    expect(source.loads, 2);
    expect(h.surfaces, hasLength(2));
    expect(find.textContaining('离线：显示本机加密缓存'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'own villa tap enters a real interior and returns to the same street',
    (tester) async {
      final storage = _EmptyHomePersistence();
      final repository = OfflineHomeRepository(
        storage: storage,
        selfId: 'alice',
        ownAis: const [],
      );
      final source = _Source(_street(offline: true, furnished: true));
      final page = await _Harness(
        source,
        homeRepository: repository,
      ).connect(tester);
      expect(page.payloads('home'), isEmpty);

      page.say('tap', {'kind': 'villa', 'id': 'alice'});
      await tester.pump();
      await tester.pump();
      await tester.pump();

      final home = page.payloads('home').single;
      expect(home['localDefault'], isTrue);
      expect(((home['space'] as Map)['rooms'] as List), isNotEmpty);
      expect(find.text('我的家（离线）'), findsOneWidget);
      expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
      expect(source.presenceCalls, 1, reason: 'offline presence stays frozen');

      expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

      await tester.tap(find.byKey(const Key('street3d-exit-home')));
      await tester.pump();
      expect(
        page.sent.map((m) => m['type']),
        containsAllInOrder(['home-exit', 'layout', 'focus', 'presence']),
      );
      expect(page.payloads('focus').last, {'kind': 'overview'});
      expect(page.sent.last['type'], 'presence');
      expect(find.text('3D 街区'), findsOneWidget);
      expect(find.byKey(const Key('street3d-home-interior')), findsNothing);

      // The same renderer never turns another user's exterior zoom into entry.
      page.say('tap', {'kind': 'villa', 'id': 'bob'});
      await tester.pump();
      expect(page.payloads('home'), hasLength(1));
      expect(find.text('3D 街区'), findsOneWidget);
      expect(storage.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'empty offline street gets a self-only default home, not an error',
    (tester) async {
      final storage = _EmptyHomePersistence();
      final source = _Source(_street())
        ..loadError = const HostRequestException(
          Failure(
            FailureCode.unavailable,
            'cache empty',
            details: {'offlineCacheEmpty': true},
          ),
        );
      final page = await _Harness(
        source,
        homeRepository: OfflineHomeRepository(
          storage: storage,
          selfId: 'alice',
          ownAis: const [],
        ),
      ).connect(tester);

      expect(find.text('本机还没有街区缓存'), findsNothing);
      final spaces = page.payloads('layout').single['spaces'] as List;
      expect(spaces, hasLength(1));
      expect((spaces.single as Map)['spaceId'], 'alice');
      expect((spaces.single as Map)['label'], '本机默认自宅（未保存）');
      expect(find.textContaining('待联网同步'), findsNothing);
      expect(storage.writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a presence response crossing home entry is not published', (
    tester,
  ) async {
    final source = _Source(_street())..presenceGate = Completer();
    final page = await _Harness(
      source,
      homeRepository: OfflineHomeRepository(
        storage: _EmptyHomePersistence(),
        selfId: 'alice',
        ownAis: const [],
      ),
    ).connect(tester);
    expect(page.types, isNot(contains('presence')));

    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
    source.presenceGate!.complete(source.records);
    await tester.pump();

    expect(page.types, isNot(contains('presence')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('resuming inside home does not restart street polling', (
    tester,
  ) async {
    final source = _Source(_street(offline: true, furnished: true));
    final page = await _Harness(
      source,
      homeRepository: OfflineHomeRepository(
        storage: _EmptyHomePersistence(),
        selfId: 'alice',
        ownAis: const [],
      ),
    ).connect(tester);
    page.say('tap', {'kind': 'villa', 'id': 'alice'});
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
    final callsInHome = source.presenceCalls;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();

    expect(source.presenceCalls, callsInHome);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('without a 3D view or a host the page says so', (tester) async {
    await tester.pumpWidget(_Harness(_Source(_street()), android: false).app());
    expect(find.text('这个平台还不能显示 3D 街区'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    await tester.pumpWidget(_Harness(null).app());
    expect(find.text('没有连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('street3d-retry')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  group('v1.4 walk authority', () {
    Future<void> settle(WidgetTester tester) async {
      // Widget tests run in fake async: pump flushes the microtasks the walk
      // round-trip completes on (a real Future.delayed would never elapse).
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    testWidgets('hello-ack enables walk and input yields a player correction', (
      tester,
    ) async {
      final source = _WalkSource(_street());
      final page = await _Harness(source).connect(tester);
      final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
      expect((ack['payload'] as Map)['config'], containsPair('walk', true));

      page.say('input', {
        'seq': 3,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.intents, [(1.0, 0.0, 3)]);
      final players = page.payloads('player');
      expect(players, hasLength(1));
      expect(players.single, {'seq': 3, 'x': 0.5, 'z': -1.0, 'yaw': 1.57});
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('offline street keeps the player local (no walk, no input)', (
      tester,
    ) async {
      final source = _WalkSource(_street(offline: true));
      final page = await _Harness(source).connect(tester);
      final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
      expect(
        ((ack['payload'] as Map)['config'] as Map).containsKey('walk'),
        isFalse,
      );
      page.say('input', {
        'seq': 1,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.calls, 0);
      expect(page.payloads('player'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'W6: default handshake sends high tier, adaptiveResolution=false and stats off',
      (tester) async {
        final source = _WalkSource(_street());
        final page = await _Harness(source).connect(tester);
        final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
        final config = (ack['payload'] as Map)['config'] as Map;
        expect(config['quality'], 'high');
        expect(config['adaptiveResolution'], false);
        expect(config['statsIntervalMs'], 0);
        expect(config['walk'], true);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'W6: capture mode sends mid tier + stats 1000, records windows and replays on reload',
      (tester) async {
        final source = _WalkSource(_street());
        final telemetry = Street3DTelemetryController(limit: 2);
        final page = await _Harness(
          source,
          quality: Street3DQuality.mid,
          captureStats: true,
          telemetry: telemetry,
        ).connect(tester);
        final ack = page.sent.firstWhere((m) => m['type'] == 'hello-ack');
        final config = (ack['payload'] as Map)['config'] as Map;
        expect(config['quality'], 'mid');
        expect(config['adaptiveResolution'], false);
        expect(config['statsIntervalMs'], 1000);

        Map<String, Object?> statsPayload(int seq) => {
          'fps': 29.9,
          'frameMs': 3.2,
          'calls': 71,
          'mode': 'running',
          'residents': {'shown': 7, 'culled': 3, 'unplaced': 1},
          'heapUsedMb': 48.2,
          'window': {
            'frames': 30,
            'durationMs': 1000,
            'windowSeq': seq,
            'segment': 1,
            'dropped': 0,
            'intervalCount': 2,
            'intervalsUs': [33400, 33300],
            'fps': 29.98,
            'p50Ms': 33.4,
            'p95Ms': 33.4,
            'p99Ms': 33.4,
            'slow1MeanMs': 33.4,
            'low1Fps': null,
            'low1Unavailable': 'sample_below_100',
          },
          'profile': {
            'quality': 'mid',
            'profileVersion': 1,
            'adaptiveResolution': false,
            'pixelRatio': 1.5,
            'renderScale': 1,
            'bufferWidth': 780,
            'bufferHeight': 1688,
            'antialias': true,
            'shadowMapSize': 2048,
          },
        };
        page.say('stats', statsPayload(1));
        await tester.pump();
        expect(telemetry.windows, hasLength(1));
        expect(telemetry.windows.single.window!.frames, 30);
        expect(telemetry.toWebStatsJson(), {
          'samples': [
            {
              'frames': 30,
              'durationMs': 1000,
              'mode': 'running',
              'shown': 7,
              'culled': 3,
            },
          ],
        });
        expect(
          (telemetry.toExportJson()['windows'] as List).single,
          containsPair('heapUsedMb', 48.2),
        );

        // A reloaded page says hello again: the same explicit config is re-sent.
        page.say('hello', _hello);
        await tester.pump();
        final acks = page.sent.where((m) => m['type'] == 'hello-ack').toList();
        expect(acks, hasLength(2));
        final replay = (acks.last['payload'] as Map)['config'] as Map;
        expect(replay['quality'], 'mid');
        expect(replay['adaptiveResolution'], false);
        expect(replay['statsIntervalMs'], 1000);

        // The ring keeps the newest windows and counts drops.
        page.say('stats', statsPayload(2));
        page.say('stats', statsPayload(3));
        await tester.pump();
        expect(telemetry.windows, hasLength(2));
        expect(telemetry.windows.first.window!.windowSeq, 2);
        expect(telemetry.received, 3);
        expect(telemetry.dropped, 1);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('in-flight intents merge to the newest one', (tester) async {
      final source = _WalkSource(_street());
      final page = await _Harness(source).connect(tester);
      page.say('input', {
        'seq': 1,
        'move': {'x': 1.0, 'z': 0.0},
      });
      page.say('input', {
        'seq': 2,
        'move': {'x': 0.0, 'z': 1.0},
      });
      await settle(tester);
      expect(source.intents, [(1.0, 0.0, 1), (0.0, 1.0, 2)]);
      expect(page.payloads('player'), hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an old host without the walk route leaves the page local', (
      tester,
    ) async {
      final source = _WalkSource(_street())..walkError = _down;
      final page = await _Harness(source).connect(tester);
      page.say('input', {
        'seq': 5,
        'move': {'x': 1.0, 'z': 0.0},
      });
      await settle(tester);
      expect(source.calls, 1);
      expect(page.payloads('player'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('v1.6 door and indoor walk', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    testWidgets(
      'enter-home applies host layout; door-interact sends door-state',
      (tester) async {
        final source = _DoorSource(_street(furnished: true));
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice', 'doorId': 'front'});
        await settle(tester);
        expect(source.enters, [('alice', 'front')]);
        expect(page.types, contains('home'));
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);

        page.say('door-interact', {'doorId': 'front', 'open': true});
        await settle(tester);
        expect(source.doors, [('alice', 'front', true)]);
        expect(page.payloads('door-state').single, {
          'doorId': 'front',
          'state': 'open',
          'revision': 1,
        });
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('room-change is forwarded to the host before switching room', (
      tester,
    ) async {
      final source = _DoorSource(_street(furnished: true));
      final page = await _Harness(source).connect(tester);
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      page.say('room-change', {'roomId': 'bedroom'});
      await settle(tester);
      expect(source.rooms, [('alice', 'bedroom', 1)]);
      expect(page.types, contains('home-room'));
      expect(page.payloads('home-room').single['roomId'], 'bedroom');
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('R3/W3 home sync and indoor authority', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
    }

    _HomeSyncSource sourceWithEntry({
      List<WorldDoorState> doors = const [],
      String epoch = 'ep1',
      int seq = 4,
    }) => _HomeSyncSource(_street(furnished: true))
      ..entryEpoch = epoch
      ..entrySeq = seq
      ..entryDoors = doors;

    testWidgets(
      'enter-home restores persisted doors with revision; re-entry restores them again',
      (tester) async {
        final source = sourceWithEntry(
          doors: const [
            WorldDoorState(
              doorId: 'front',
              state: 'open',
              revision: 3,
              pendingClose: true,
            ),
            WorldDoorState(doorId: 'back', state: 'closed'),
          ],
        );
        final page = await _Harness(source).connect(tester);

        // A prior revoked subscription exists before the fresh enter receipt.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 3, revoked: true, reason: 'visit_ended'),
        );
        await settle(tester);
        expect(source.homeSync.stateFor('alice')?.revoked, isTrue);

        page.say('enter-home', {'spaceId': 'alice', 'doorId': 'front'});
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        // The enter receipt (epoch/seq) unlocked/cleared the old subscription.
        expect(source.homeSync.stateFor('alice'), isNull);
        expect(page.payloads('door-state'), [
          {
            'doorId': 'front',
            'state': 'open',
            'revision': 3,
            'pendingClose': true,
          },
          {'doorId': 'back', 'state': 'closed', 'revision': 0},
        ]);

        // Leave and re-enter: persisted doors come back from the new response.
        await tester.tap(find.byKey(const Key('street3d-exit-home')));
        await tester.pump();
        expect(page.types, contains('home-exit'));
        expect(find.text('3D 街区'), findsOneWidget);

        source.entryDoors = const [
          WorldDoorState(doorId: 'front', state: 'closed', revision: 4),
          WorldDoorState(
            doorId: 'back',
            state: 'locked',
            revision: 1,
            reason: 'locked_by_owner',
          ),
        ];
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        expect(page.payloads('door-state').skip(2).toList(), [
          {'doorId': 'front', 'state': 'closed', 'revision': 4},
          {
            'doorId': 'back',
            'state': 'locked',
            'revision': 1,
            'reason': 'locked_by_owner',
          },
        ]);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'live host friendship through stationary room page',
      (tester) async {
        const limit = Duration(seconds: 20);
        final socket = (await tester.runAsync(
          () => Socket.connect(
            InternetAddress.loopbackIPv4,
            int.parse(Platform.environment['W7_LIVE_PORT']!),
            timeout: limit,
          ),
        ))!;
        addTearDown(socket.destroy);
        final lines = StreamIterator(
          socket
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter()),
        );
        final frames = <Map>[];
        Future<void> receive() async {
          final line = await tester.runAsync(() async {
            if (!await lines.moveNext().timeout(limit)) {
              throw StateError('host disconnected');
            }
            return lines.current;
          });
          frames.add(jsonDecode(line!) as Map);
          // ignore: avoid_print
          print('received seq ${frames.last["payload"]["seq"]}');
        }

        // 生产好友路由：宿主真实挂载的 friendship HTTP 路由，经 FriendsApi +
        // HostConnection 读取（不是测试里的 friendState 变量）。
        final friendApi = HttpOverrides.runZoned(
          () => FriendsApi(
            HostConnection(
              Uri.parse(
                'http://127.0.0.1:${Platform.environment['W7_FRIEND_HTTP_PORT']!}',
              ),
              'guest1',
            ),
          ),
          createHttpClient: (context) =>
              _RealHttpOverrides().createHttpClient(context),
        );
        addTearDown(() => friendApi.connection.client.close(force: true));

        // 第 0 帧是 v1：页面必须先把 v1 真正跑到 ready，宿主才切 v2。
        await receive();
        final source = sourceWithEntry(
          doors: const [],
          epoch: frames.first['payload']['epoch'] as String,
        );
        source.street.people['owner_b'] = const Street3DPerson(
          'Owner',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-read-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final v1Bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final v2Bytes = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final v1Digest = vrmSha256Hex(v1Bytes);
        final v2Digest = vrmSha256Hex(v2Bytes);
        final liveRef = PublicVrmRef(
          ownerId: 'owner_b',
          assetId: 'asset-v2',
          sha256: v2Digest,
          sizeBytes: v2Bytes.length,
        );
        final chunks = _DelayedChunks()
          ..serveChunks = true
          ..downloads['asset'] = v1Bytes
          ..downloads['asset-v2'] = v2Bytes
          ..delayIndex = 1
          ..explicitArm = true;
        final service = PublicVrmService(
          accountId: 'guest1',
          api: chunks,
          cacheDir: dir,
        );
        final v1File = File(service.roomPath(v1Digest));
        final file = File(service.roomPath(v2Digest));
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: friendApi.state,
        ).connect(tester) as _RoomSurface;

        var cursor = (frames.first['payload']['seq'] as int) - 1;
        Map<String, Object?>? lastPayload;
        // The live host normally pushes at 2–5Hz. During real-time waits in this
        // test it is idle, so keep the subscription live without changing the
        // resident/reference projection; otherwise the controller's wall-clock
        // stale check freezes and a later frame legitimately resets the budget.
        void keepAlive() {
          final payload = lastPayload;
          if (payload == null) return;
          payload['seq'] = ++cursor;
          source.homeSync.acceptSnapshot(payload);
        }

        /// 同时推进 fake 帧时钟与真实好友路由 HTTP。
        Future<void> until(bool Function() done) async {
          final watch = Stopwatch()..start();
          while (!done()) {
            if (watch.elapsed > limit) {
              fail('room event timeout: ${chunks.requestLog}');
            }
            keepAlive();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        /// 只推进时钟（不等待条件），用来证明预算用尽后不再有新请求。
        Future<void> pass({int rounds = 20}) async {
          for (var i = 0; i < rounds; i++) {
            keepAlive();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Future<void> deliver(int index, {bool staleSeq = false}) async {
          final wire = frames[index];
          final payload = Map<String, Object?>.from(wire['payload'] ?? wire);
          // The existing page fixture names its local room alice.
          payload['spaceId'] = 'alice';
          for (final row in payload['residents'] as List) {
            row['spaceId'] = 'alice';
          }
          // 旧帧重投保持捕获到的旧 seq（由 HomeSyncController 丢弃）；其余帧用
          // 单调 cursor 推进，避免与合成的旧帧撞 seq。
          final captured = payload['seq'] as int;
          payload['seq'] = staleSeq ? captured : ++cursor;
          WorldSnapshot.fromJson(payload);
          source.homeSync.acceptSnapshot(payload);
          lastPayload = payload;
          await settle(tester);
        }

        void logTrace(String stage, int index) {
          // w7Trace 是宿主测试手工帧计数；生产授权代次单独记录，二者不混用。
          // ignore: avoid_print
          print(
            'W7CLIENT $stage frame=$index '
            'manualTrace=${jsonEncode(frames[index]['w7Trace'])} '
            'productionAuthGeneration=${service.authorizationGeneration('owner_b')} '
            'registered=${page.registered.keys.toList()}',
          );
        }

        Object? reference() =>
            (page.payloads('home-presence').last['residents'] as List)
                .firstWhere(
                  (row) => row['residentId'] == 'owner_b',
                )['publicVrm'];

        // ---- v1 到 ready：真实下载、缓存落盘、替身 surface 登记 v1 ----
        await deliver(0);
        await until(
          () =>
              reference() != null &&
              page.registered.containsKey('$v1Digest.glb'),
        );
        expect(v1File.existsSync(), isTrue);
        expect(page.registered, {'$v1Digest.glb': v1File.path});
        expect(chunks.indexes, [0, 1]);
        logTrace('v1-ready', 0);
        socket.writeln('v1-ready');

        // ---- 切 v2：旧引用撤回、旧缓存清理、登记替换 ----
        for (var i = 0; i < 3; i++) {
          await receive();
        }
        await deliver(1);
        await until(
          () =>
              reference() != null &&
              page.registered.containsKey('$v2Digest.glb'),
        );
        expect(file.existsSync(), isTrue);
        await until(() => !v1File.existsSync());
        expect(v1File.existsSync(), isFalse, reason: '换版后旧缓存必须清理');
        expect(page.registered, {'$v2Digest.glb': file.path});
        expect(chunks.indexes, [0, 1, 0, 1]);
        await deliver(2);
        await until(() => !file.existsSync());
        expect(reference(), isNull);
        expect(page.registered, isEmpty);

        chunks.armLateFinal(liveRef);
        await deliver(3);
        await until(() => chunks.started.isCompleted);
        expect(reference(), isNull);
        socket.writeln('downloading');
        await receive();
        await deliver(4);
        expect(chunks.aborted.isCompleted, isTrue);
        chunks.release.complete();
        await until(
          () => dir.listSync().every((entry) => !entry.path.endsWith('.part')),
        );
        await until(() => !file.existsSync());
        await settle(tester);
        expect(chunks.indexes, [
          0,
          1,
          0,
          1,
          0,
          1,
        ], reason: 'the cancelled v2 final chunk cannot add another resolve');
        expect(file.existsSync(), isFalse);
        expect(page.registered, isEmpty);
        expect(reference(), isNull);

        // ---- 撤权后重投旧 publicVrm 帧：旧 seq 丢弃；更高 seq 仍被门控 ----
        final staleBase = chunks.indexes.length;
        final seqAfterBlock = source.homeSync.stateFor('alice')!.seq;
        await deliver(3, staleSeq: true);
        expect(
          source.homeSync.stateFor('alice')!.seq,
          seqAfterBlock,
          reason: '旧 seq 帧必须被 HomeSyncController 丢弃',
        );
        expect(chunks.indexes.length, staleBase);
        expect(reference(), isNull);
        // 宿主拒读（真实好友路由此刻为 blocked）：带更高 seq 的旧引用只能进入
        // 有界退避重试，预算用尽后不得再产生请求。
        chunks.outage = VrmDownloadFailure.unavailable;
        await deliver(3);
        await until(() => chunks.indexes.length >= staleBase + 5);
        expect(reference(), isNull);
        expect(page.registered, isEmpty);
        expect(file.existsSync(), isFalse);
        await pass();
        expect(chunks.indexes.length, staleBase + 5);
        expect(reference(), isNull);
        logTrace('revoked-stale', 3);
        socket.writeln('revoked');

        // ---- 仅解封、未重新加好友：旧帧不得复活旧结果 ----
        await receive();
        await deliver(5);
        expect(reference(), isNull);
        expect(chunks.indexes.length, staleBase + 5);
        expect(file.existsSync(), isFalse);
        final seqHidden = source.homeSync.stateFor('alice')!.seq;
        await deliver(3, staleSeq: true);
        expect(source.homeSync.stateFor('alice')!.seq, seqHidden);
        await deliver(3);
        await pass();
        expect(chunks.indexes.length, staleBase + 5);
        expect(reference(), isNull);
        expect(page.registered, isEmpty);
        socket.writeln('still-hidden');

        // ---- 重新成为好友且共享有效：生产好友路由确认后才重新逐块鉴权 ----
        await receive();
        chunks.outage = null;
        final generationBeforeGrant = service.authorizationGeneration(
          'owner_b',
        );
        await deliver(6);
        await until(() => reference() != null);
        expect(page.registered, {'$v2Digest.glb': file.path});
        expect(file.existsSync(), isTrue);
        expect(chunks.indexes.length, staleBase + 7);
        expect(
          service.authorizationGeneration('owner_b'),
          greaterThan(generationBeforeGrant),
          reason: '只有生产好友路由确认才推进授权代次',
        );
        logTrace('regranted', 6);
        // 再次授权后重投旧 publicVrm 帧：旧 seq 丢弃；旧结果不复活，也不产生
        // 新的 token/分块——显示的仍是当前授权下的新鲜结果。
        final regrantedBase = chunks.indexes.length;
        final generationAfterGrant = service.authorizationGeneration('owner_b');
        final seqGranted = source.homeSync.stateFor('alice')!.seq;
        await deliver(3, staleSeq: true);
        expect(source.homeSync.stateFor('alice')!.seq, seqGranted);
        await deliver(3);
        await pass();
        expect(chunks.indexes.length, regrantedBase);
        expect(
          service.authorizationGeneration('owner_b'),
          generationAfterGrant,
        );
        expect(reference(), isNotNull);
        socket.writeln('visible');

        // ---- 第二轮撤权：同样重投旧帧核对不复活 ----
        await receive();
        await deliver(7);
        expect(reference(), isNull);
        expect(page.registered, isEmpty);
        await until(() => !file.existsSync());
        final staleBase2 = chunks.indexes.length;
        chunks.outage = VrmDownloadFailure.unavailable;
        await deliver(3, staleSeq: true);
        await deliver(3);
        await until(() => chunks.indexes.length >= staleBase2 + 5);
        await pass();
        expect(chunks.indexes.length, staleBase2 + 5);
        expect(reference(), isNull);
        expect(page.registered, isEmpty);
        expect(file.existsSync(), isFalse);
        socket.writeln('revoked');

        await receive();
        await deliver(8);
        expect(reference(), isNull);
        expect(chunks.indexes.length, staleBase2 + 5);
        socket.writeln('still-hidden');

        await receive();
        chunks.outage = null;
        await deliver(9);
        await until(() => reference() != null);
        expect(page.registered, {'$v2Digest.glb': file.path});
        expect(file.existsSync(), isTrue);
        expect(chunks.indexes.length, staleBase2 + 7);
        logTrace('restored', 9);
        socket.writeln('restored');

        await tester.pumpWidget(const SizedBox());
        // 让在途好友路由 poll 收尾，避免残留定时器。
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      },
      skip:
          Platform.environment['W7_LIVE_PORT'] == null ||
          Platform.environment['W7_FRIEND_HTTP_PORT'] == null,
    );

    testWidgets(
      'replay host friendship frames through the stationary room page',
      (tester) async {
        final file = Platform.environment['W7_ROOM_FRAMES']!;
        final frames = jsonDecode(File(file).readAsStringSync()) as List;
        // 范围声明：replay 只驱动宿主捕获的帧序列与 HomeSyncController 的
        // seq/epoch 门禁，核对 home-presence 元数据；它不注入 PublicVrmService，
        // 因此不覆盖解析/缓存/roomFiles/授权门控（那部分由 live 覆盖）。
        // ignore: avoid_print
        print('W7REPLAY metadata-only frames=${frames.length}');
        expect(frames, hasLength(9));
        expect(frames.map((frame) => frame['w7Trace']['label']), [
          'v1-shared',
          'version-switched',
          'v2-sharing-closed',
          'v2-sharing-reopened',
          'initial-shared',
          'blocked',
          'unblocked-still-hidden',
          'resubscribed-still-hidden',
          'reaccepted',
        ]);
        expect(frames.map((frame) => frame['w7Trace']['op']), [
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
          9,
        ]);
        expect(frames.map((frame) => frame['w7Trace']['authGeneration']), [
          1,
          1,
          1,
          1,
          1,
          2,
          2,
          2,
          3,
        ]);
        final source = sourceWithEntry(
          doors: const [],
          epoch: frames.first['payload']['epoch'] as String,
        );
        source.street.people['owner_b'] = const Street3DPerson(
          'Owner',
          Street3DRole.friend,
        );
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Future<void> deliver(int index) async {
          final wire = frames[index] as Map;
          final payload = Map<String, Object?>.from(wire['payload'] ?? wire);
          // The existing page fixture names its local room alice.
          payload['spaceId'] = 'alice';
          for (final row in payload['residents'] as List) {
            row['spaceId'] = 'alice';
          }
          WorldSnapshot.fromJson(payload);
          source.homeSync.acceptSnapshot(payload);
          await settle(tester);
        }

        Object? reference() =>
            (page.payloads('home-presence').last['residents'] as List)
                .firstWhere(
                  (row) => row['residentId'] == 'owner_b',
                )['publicVrm'];
        await deliver(0);
        expect(page.payloads('home-presence'), isNotEmpty);
        expect(reference(), isNotNull);
        await deliver(1);
        expect(reference(), isNotNull);
        await deliver(2);
        expect(reference(), isNull);
        await deliver(3);
        expect(reference(), isNotNull);
        await deliver(4);
        expect(reference(), isNotNull);
        await deliver(5);
        expect(reference(), isNull);
        // 撤权后重投旧 seq 帧：控制器按 seq 丢弃，元数据不得回滚。
        final seqAfterBlock = source.homeSync.stateFor('alice')!.seq;
        await deliver(3);
        expect(source.homeSync.stateFor('alice')!.seq, seqAfterBlock);
        expect(reference(), isNull);
        await deliver(6);
        expect(reference(), isNull);
        await deliver(7);
        expect(reference(), isNull);
        await deliver(8);
        expect(reference(), isNotNull);
        await tester.pumpWidget(const SizedBox());
      },
      skip: Platform.environment['W7_ROOM_FRAMES'] == null,
    );

    testWidgets(
      'room model revalidates on same reference and revocation never redisplays',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2160);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-retry-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = FakePublicHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final file = File(service.roomPath(digest));
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        Object? reference() =>
            (page.payloads('home-presence').last['residents'] as List)
                .firstWhere(
                  (row) => row['residentId'] == 'friend',
                )['publicVrm'];

        // The room resolves and registers the friend's model; the page gets the
        // verified digest only after registration.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        Future<void> waitFor(bool Function() done, {int rounds = 40}) async {
          for (var i = 0; i < rounds && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await waitFor(() => page.registered.values.isNotEmpty);
        expect(page.registered.keys, contains('$digest.glb'));
        expect(page.registered.values, contains(file.path));
        expect(reference(), isNotNull);

        // Disconnect/freeze and recovery: the stream drops, then a fresh frame
        // arrives. The previously ready same-reference model is revalidated against
        // the host (no blind cache hit). While the host is unreachable the model
        // stays hidden and the screen retries on a bounded schedule; once the host
        // answers the same reference revalidates and the model returns.
        host.outage = VrmDownloadFailure.network;
        final beforeReconnect = host.chunkRequests;
        source.homeSync.onConnectionLost();
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 6,
            residents: [resident()],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 2},
            ],
          ),
        );
        await settle(tester);
        await waitFor(() => host.chunkRequests > beforeReconnect);
        expect(
          host.chunkRequests,
          greaterThan(beforeReconnect),
          reason: 'same reference revalidated after reconnect',
        );
        final afterFirstProbe = host.chunkRequests;
        await waitFor(() => page.registered.isEmpty);
        expect(
          page.registered,
          isEmpty,
          reason: 'hidden while the host is unreachable',
        );
        expect(reference(), isNull);
        expect(
          file.existsSync(),
          isTrue,
          reason: 'outage keeps the controlled cache',
        );
        // Drive the retry timer: bounded retries (0.5s/1s/2s/4s).
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
        final outageRetries = host.chunkRequests - afterFirstProbe;
        expect(
          outageRetries,
          greaterThanOrEqualTo(2),
          reason: 'bounded retries while offline',
        );
        expect(
          outageRetries,
          lessThanOrEqualTo(8),
          reason: 'retry budget is bounded',
        );
        expect(
          service.resolvesByOwner['friend'],
          6,
          reason: 'one ready resolve plus five exhausted reconnect attempts',
        );
        expect(page.registered, isEmpty, reason: 'still hidden while offline');
        // Recovery: the host answers again and a valid reconnect happens (the
        // stream drops and a fresh snapshot arrives); the same reference
        // revalidates under a fresh budget.
        host.outage = null;
        source.homeSync.onConnectionLost();
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 7,
            residents: [resident()],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 3},
            ],
          ),
        );
        await settle(tester);
        await waitFor(() => page.registered.values.isNotEmpty);
        expect(
          page.registered.keys,
          contains('$digest.glb'),
          reason: 'same reference revalidates after recovery',
        );
        expect(page.registered.values, contains(file.path));
        expect(reference(), isNotNull);
        expect(
          service.resolvesByOwner['friend'],
          7,
          reason: 'a genuine reconnect replenishes the exhausted same-reference budget',
        );

        // Revocation: the friend is revoked and frames keep arriving; the model,
        // the registered file and the controlled cache are gone and never return.
        final revoking = service.revokeFriend('friend');
        await waitFor(() => !file.existsSync());
        expect(
          file.existsSync(),
          isFalse,
          reason: 'controlled cache purged on revoke',
        );
        unawaited(revoking);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 8,
            residents: [resident()],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 4},
            ],
          ),
        );
        await settle(tester);
        await waitFor(() => page.registered.isEmpty);
        expect(
          page.registered,
          isEmpty,
          reason: 'revoked owner is not re-shown',
        );
        expect(reference(), isNull);
        expect(file.existsSync(), isFalse);
        final requestsAtRevoke = host.chunkRequests;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 9,
            residents: [resident()],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 5},
            ],
          ),
        );
        await settle(tester);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(host.chunkRequests, lessThanOrEqualTo(requestsAtRevoke));
        expect(reference(), isNull);
        expect(file.existsSync(), isFalse);
        expect(page.registered, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets('revoked room model never gets a new resolve or recursion', (
      tester,
    ) async {
      final source = sourceWithEntry(doors: const [], epoch: 'ep1');
      source.street.people['friend'] = const Street3DPerson(
        'Friend',
        Street3DRole.friend,
      );
      final dir = Directory.systemTemp.createTempSync('w7-deny-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
      final digest = vrmSha256Hex(bytes);
      final host = FakePublicHost()
        ..serveChunks = true
        ..downloads['asset'] = bytes;
      final service = _CountingVrmService(
        accountId: 'guest1',
        api: host,
        cacheDir: dir,
      );
      final page = await _Harness(
        source,
        publicVrm: service,
      ).connect(tester) as _RoomSurface;
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      Map<String, Object?> resident() => _homeResident('friend')
        ..['publicVrm'] = {
          'ownerId': 'friend',
          'assetId': 'asset',
          'sha256': digest,
          'sizeBytes': bytes.length,
        };
      Future<void> waitFor(bool Function() done, {int rounds = 40}) async {
        for (var i = 0; i < rounds && !done(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      source.homeSync.acceptSnapshot(
        _homeSnapshot(seq: 5, residents: [resident()]),
      );
      await settle(tester);
      await waitFor(() => page.registered.values.isNotEmpty);
      final beforeRevoke = service.resolves;
      expect(beforeRevoke, 1);
      final revoking = service.revokeFriend('friend');
      await waitFor(() => !File(service.roomPath(digest)).existsSync());
      unawaited(revoking);
      // Frames keep arriving (same reference, same signature) after the revoke.
      for (final seq in [6, 7, 8]) {
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: seq,
            residents: [resident()],
            doors: [
              {'doorId': 'front', 'state': 'closed', 'revision': seq - 4},
            ],
          ),
        );
        await settle(tester);
      }
      await waitFor(() => page.registered.isEmpty);
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      // Never a new resolve token for the revoked owner, no re-show, no cache.
      expect(
        service.resolves,
        beforeRevoke,
        reason: 'revoked owner must not get a new resolve token',
      );
      expect(page.registered, isEmpty);
      expect(File(service.roomPath(digest)).existsSync(), isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('room model retry budget survives frames and other residents', (
      tester,
    ) async {
      final source = sourceWithEntry(doors: const [], epoch: 'ep1');
      source.street.people['friend'] = const Street3DPerson(
        'Friend',
        Street3DRole.friend,
      );
      final dir = Directory.systemTemp.createTempSync('w7-budget-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
      final digest = vrmSha256Hex(bytes);
      final host = FakePublicHost()
        ..serveChunks = true
        ..downloads['asset'] = bytes;
      final service = _CountingVrmService(
        accountId: 'guest1',
        api: host,
        cacheDir: dir,
      );
      final page = await _Harness(
        source,
        publicVrm: service,
      ).connect(tester) as _RoomSurface;
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      Map<String, Object?> resident() => _homeResident('friend')
        ..['publicVrm'] = {
          'ownerId': 'friend',
          'assetId': 'asset',
          'sha256': digest,
          'sizeBytes': bytes.length,
        };
      Future<void> pumpFor(int rounds) async {
        for (var i = 0; i < rounds; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
      }

      var keepAliveSeq = 4;
      var keepAliveRef = resident();
      void keepAlive() {
        // A same-signature frame from the host: keeps the controller from
        // mis-detecting a freeze on the real-time stale check (test artifact).
        keepAliveSeq++;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: keepAliveSeq,
            residents: [keepAliveRef],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 1},
            ],
          ),
        );
      }

      Future<void> pumpUntilStable() async {
        var last = -1;
        var stable = 0;
        for (var i = 0; i < 60 && stable < 3; i++) {
          await pumpFor(2);
          keepAlive();
          await tester.pump();
          await pumpFor(2);
          if (service.resolves == last) {
            stable++;
          } else {
            last = service.resolves;
            stable = 0;
          }
        }
      }

      // The host is unreachable the whole time: budget is exhausted after the
      // initial attempt and retries.
      host.outage = VrmDownloadFailure.network;
      source.homeSync.acceptSnapshot(
        _homeSnapshot(seq: 5, residents: [resident()]),
      );
      await settle(tester);
      await pumpUntilStable();
      final afterBudget = service.resolves;
      expect(
        afterBudget,
        greaterThanOrEqualTo(2),
        reason: 'initial attempt plus bounded retries',
      );
      // Same-signature replay, another resident joining, and door changes all
      // arrive: none may reset the budget or trigger new resolves.
      for (final seq in [6, 7, 8]) {
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: seq,
            residents: [
              resident(),
              if (seq >= 7) _homeResident('ai-1', cellId: 'living'),
            ],
            doors: [
              {'doorId': 'front', 'state': 'closed', 'revision': seq - 4},
            ],
          ),
        );
        await settle(tester);
      }
      await pumpUntilStable();
      expect(
        service.resolves,
        afterBudget,
        reason: 'frames/other residents/door changes must not reset the budget',
      );
      expect(page.registered, isEmpty);
      // Reference update resets the budget: a new reference resolves again.
      final newBytes = Uint8List(VrmPublicLimits.chunkBytes + 2)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
      final newDigest = vrmSha256Hex(newBytes);
      host.downloads['asset2'] = newBytes;
      final service2 = PublicVrmService(
        accountId: 'guest1',
        api: host,
        cacheDir: dir,
      );
      expect(service2.roomPath(newDigest), isNot(service2.roomPath(digest)));
      final updated = _homeResident('friend')
        ..['publicVrm'] = {
          'ownerId': 'friend',
          'assetId': 'asset2',
          'sha256': newDigest,
          'sizeBytes': newBytes.length,
        };
      final serviceBefore = service.resolves;
      keepAliveRef = updated;
      if (keepAliveSeq < 9) keepAliveSeq = 9;
      source.homeSync.acceptSnapshot(
        _homeSnapshot(
          seq: 9,
          residents: [updated],
          doors: const [
            {'doorId': 'front', 'state': 'closed', 'revision': 5},
          ],
        ),
      );
      await settle(tester);
      await pumpUntilStable();
      expect(
        service.resolves,
        greaterThan(serviceBefore),
        reason: 'a reference update resets the budget and resolves the new reference',
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'only a new grant replenishes an exhausted same-reference budget',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-new-grant-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-friend'] = bytes
          ..failOwners.add('friend');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        var friendState = FriendState.none;
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: (id) async => friendState,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset-friend',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 60 && (service.resolvesByOwner['friend'] ?? 0) < 5;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(service.resolvesByOwner['friend'], 5);
        for (
          var i = 0;
          i < 20 && service.inFlightByOwner.containsKey('friend');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(service.inFlightByOwner['friend'] ?? 0, 0);
        final exhaustedTokens = service.tokensByOwner['friend'] ?? 0;
        final exhaustedChunks = host.chunkRequestsByOwner['friend'] ?? 0;
        for (final seq in [6, 7]) {
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: seq, residents: [resident()]),
          );
          await settle(tester);
          await tester.pump(const Duration(seconds: 2));
        }
        expect(service.resolvesByOwner['friend'], 5);
        expect(service.tokensByOwner['friend'], exhaustedTokens);
        expect(host.chunkRequestsByOwner['friend'], exhaustedChunks);

        host.failOwners.remove('friend');
        await tester.runAsync(() => service.restoreFriend('friend'));
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 8, residents: [resident()]),
        );
        await settle(tester);
        await tester.pump(const Duration(seconds: 2));
        expect(
          service.resolvesByOwner['friend'],
          5,
          reason: 'a manual service restore is not a production host grant',
        );
        expect(service.tokensByOwner['friend'], exhaustedTokens);
        expect(host.chunkRequestsByOwner['friend'], exhaustedChunks);

        friendState = FriendState.friends;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 9, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 60 && !page.registered.keys.contains('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registered.keys, contains('$digest.glb'));
        expect(service.resolvesByOwner['friend'], 6);
        expect(service.tokensByOwner['friend'], exhaustedTokens + 1);
        expect(host.chunkRequestsByOwner['friend'], exhaustedChunks + 2);
        expect(service.inFlightByOwner['friend'] ?? 0, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'transient chunk failure recovers same reference by backoff without reconnect',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        source.street.people['b'] = const Street3DPerson(
          'B',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-backoff-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytesA = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final bytesB = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final digestA = vrmSha256Hex(bytesA);
        final digestB = vrmSha256Hex(bytesB);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-a'] = bytesA
          ..downloads['asset-b'] = bytesB
          ..failOwners.add('a');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident(String id, String digest, int size) =>
            _homeResident(id)
              ..['publicVrm'] = {
                'ownerId': id,
                'assetId': 'asset-$id',
                'sha256': digest,
                'sizeBytes': size,
              };
        Future<void> waitFor(bool Function() done, {int rounds = 300}) async {
          for (var i = 0; i < rounds && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 10));
          }
        }

        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            residents: [
              resident('a', digestA, bytesA.length),
              resident('b', digestB, bytesB.length),
            ],
          ),
        );
        await settle(tester);
        await waitFor(
          () =>
              page.registered.keys.contains('$digestB.glb') &&
              (service.resolvesByOwner['a'] ?? 0) == 1 &&
              !service.inFlightByOwner.containsKey('a'),
        );
        expect(service.tokensByOwner['a'], 1);
        expect(host.chunkRequestsByOwner['a'], 1);
        expect(page.registered.keys, isNot(contains('$digestA.glb')));

        // Repair only the host chunk route. No snapshot, onConnectionLost, new
        // authorization or reference change is injected: the pending backoff must
        // reauthenticate the identical reference and finish its two chunks.
        host.failOwners.remove('a');
        await tester.pump(const Duration(milliseconds: 500));
        await waitFor(() => page.registered.keys.contains('$digestA.glb'));
        expect(service.resolvesByOwner['a'], 2);
        expect(service.tokensByOwner['a'], 2);
        expect(host.chunkRequestsByOwner['a'], 3);
        expect(service.inFlightByOwner['a'] ?? 0, 0);
        expect(source.homeSync.stateFor('alice')?.frozen ?? false, isFalse);
        expect(page.registered.keys, contains('$digestB.glb'));
        expect(service.resolvesByOwner['b'], 1);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'pause cancels in-flight room resolves and resume honors remaining budget',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-pause-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final chunks = _DelayedChunks()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: chunks,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        // Wait for the in-flight chunk to start.
        for (var i = 0; i < 40 && !chunks.started.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(chunks.started.isCompleted, isTrue);
        final resolvesAtPause = service.resolves;
        final tokensAtPause = service.tokensByOwner['friend'] ?? 0;
        final chunksAtPause = chunks.chunkRequests;
        // Go to background: in-flight read must be cancelled (aborted), and while
        // paused no new resolves or chunk requests may be issued.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(
          chunks.aborted.isCompleted,
          isTrue,
          reason: 'in-flight chunk cancelled on pause',
        );
        chunks.release.complete();
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(
          service.resolves,
          resolvesAtPause,
          reason: 'late in-flight timeout while paused must not start another resolve',
        );
        expect(service.tokensByOwner['friend'] ?? 0, tokensAtPause);
        expect(
          chunks.chunkRequests,
          chunksAtPause,
          reason: 'paused timeout must not issue another chunk request',
        );
        expect(service.inFlightByOwner['friend'] ?? 0, 0);
        chunks.outage = VrmDownloadFailure.timeout;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        // Immediately after resume nothing is re-resolved (the cancelled attempt
        // consumed budget; the retry window still applies).
        expect(
          service.resolves,
          resolvesAtPause,
          reason: 'resume must not immediately re-resolve outside the budget',
        );
        // Let the remaining budget schedule: resumes use the remaining attempts
        // and stay bounded (never reset).
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(
          service.resolves,
          5,
          reason: 'resume consumes exactly the remaining four attempts',
        );
        expect(page.registered, isEmpty);
        final exhaustedResolves = service.resolves;
        final exhaustedTokens = service.tokensByOwner['friend'] ?? 0;
        final exhaustedChunks = chunks.chunkRequests;
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(
          service.resolves,
          exhaustedResolves,
          reason: 'pause/resume after exhaustion must remain closed',
        );
        expect(service.tokensByOwner['friend'] ?? 0, exhaustedTokens);
        expect(chunks.chunkRequests, exhaustedChunks);
        expect(service.inFlightByOwner['friend'] ?? 0, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'invalidate cancels in-flight reads and late chunks cannot publish',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-invalidate-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final chunks = _DelayedChunks()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: chunks,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && !chunks.started.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(chunks.started.isCompleted, isTrue);
        // Freeze then unfreeze while the read is in flight: the reconnect
        // invalidation must cancel the old read and bump the generation. The
        // host is unreachable for the new generation, so any registration can
        // only come from the late old-generation chunk.
        source.homeSync.onConnectionLost();
        await settle(tester);
        chunks.outage = VrmDownloadFailure.network;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 6,
            residents: [resident()],
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 2},
            ],
          ),
        );
        await settle(tester);
        expect(
          chunks.aborted.isCompleted,
          isTrue,
          reason: 'invalidate cancels in-flight read',
        );
        // The late chunk arrives after cancellation: it must not register or show.
        chunks.release.complete();
        await settle(tester);
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
        expect(
          page.registered,
          isEmpty,
          reason: 'late chunk must not register a model',
        );
        expect(
          File(service.roomPath(digest)).existsSync(),
          isFalse,
          reason: 'late chunk must not write the controlled cache',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'late final chunk after reauth cannot commit cache or native ready',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-late-final-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final chunks = _DelayedChunks()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..delayIndex = 1;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: chunks,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && !chunks.started.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(chunks.indexes, [
          0,
          1,
        ], reason: 'the final chunk is held in flight');

        source.homeSync.onConnectionLost();
        await settle(tester);
        await tester.runAsync(() => service.restoreFriend('friend'));
        chunks.outage = VrmDownloadFailure.network;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        expect(chunks.aborted.isCompleted, isTrue);
        chunks.release.complete();
        var previousResolves = -1;
        var settledWindows = 0;
        for (var i = 0; i < 60 && settledWindows < 3; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 500));
          final resolves = service.resolvesByOwner['friend'] ?? 0;
          if (resolves == previousResolves &&
              !service.inFlightByOwner.containsKey('friend')) {
            settledWindows++;
          } else {
            settledWindows = 0;
          }
          previousResolves = resolves;
        }
        expect(
          settledWindows,
          3,
          reason:
              'bounded retries must finish before cache and teardown checks',
        );
        expect(
          page.registered,
          isEmpty,
          reason: 'old-generation native registration must not publish',
        );
        expect(
          File(service.roomPath(digest)).existsSync(),
          isFalse,
          reason: 'cancelled final chunk must not commit the controlled cache',
        );
        expect(service.inFlightByOwner['friend'] ?? 0, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'reauth invalidates pending registration before the next publish',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync(
          'w7-pending-registration-',
        );
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = FakePublicHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final surface = _ControlledRoomSurface()
          ..nextRegistrationGate = Completer<void>.sync();
        final page = await _Harness(
          source,
          publicVrm: service,
          roomSurface: surface,
        ).connect(tester) as _ControlledRoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && page.registrationCalls == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registrationCalls, 1);
        expect(page.pendingRegistration?.isCompleted, isFalse);
        final presenceBefore = page.payloads('home-presence').length;

        source.homeSync.onConnectionLost();
        await settle(tester);
        host.outage = VrmDownloadFailure.network;
        page.releaseRegistrationOnPresence = true;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        final duringReauth = page
            .payloads('home-presence')
            .skip(presenceBefore);
        expect(duringReauth, isNotEmpty);
        for (final payload in duringReauth) {
          final residents = payload['residents'] as List;
          final friend = residents.firstWhere(
            (row) => row['residentId'] == 'friend',
          );
          expect(
            friend['publicVrm'],
            isNull,
            reason: 'the old pending registration must not republish ready at reauth',
          );
        }
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registered, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'empty room reauth still revokes native files instead of returning early',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        final dir = Directory.systemTemp.createTempSync('w7-empty-reauth-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: FakePublicHost(),
          cacheDir: dir,
        );
        final surface = _ControlledRoomSurface();
        final page = await _Harness(
          source,
          publicVrm: service,
          roomSurface: surface,
        ).connect(tester) as _ControlledRoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.homeSync.acceptSnapshot(_homeSnapshot(seq: 5));
        await settle(tester);
        final clearsBefore = page.clearCalls;
        source.homeSync.onConnectionLost();
        await settle(tester);
        source.homeSync.acceptSnapshot(_homeSnapshot(seq: 6));
        await settle(tester);
        expect(
          page.clearCalls,
          greaterThan(clearsBefore),
          reason: 'even an empty room must fence old native callbacks at the reauth point',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'current native clear failure disposes and detaches only the failed surface',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        final dir = Directory.systemTemp.createTempSync('w7-clear-detach-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: FakePublicHost(),
          cacheDir: dir,
        );
        final surface = _ControlledRoomSurface()
          ..nextClearError = StateError('current clear failed');
        final page = await _Harness(
          source,
          publicVrm: service,
          roomSurface: surface,
        ).connect(tester) as _ControlledRoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        for (var i = 0; i < 20 && !page.disposed; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.disposed, isTrue);
        final acknowledgements = page.payloads('hello-ack').length;
        page.say('hello', _hello);
        await settle(tester);
        expect(
          page.payloads('hello-ack'),
          hasLength(acknowledgements),
          reason: 'a disposed surface must be detached, not continue a room session',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    for (final clearError in <Object?>[
      null,
      StateError('late old clear failed'),
    ]) {
      testWidgets(
        'late old clear ${clearError == null ? 'success' : 'failure'} preserves the new room session',
        (tester) async {
          final source = sourceWithEntry(doors: const [], epoch: 'ep1');
          source.street.people['friend'] = const Street3DPerson(
            'Friend',
            Street3DRole.friend,
          );
          final dir = Directory.systemTemp.createTempSync('w7-late-clear-');
          addTearDown(() => dir.deleteSync(recursive: true));
          final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
            ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
          final digest = vrmSha256Hex(bytes);
          final host = FakePublicHost()
            ..serveChunks = true
            ..downloads['asset'] = bytes;
          final service = _CountingVrmService(
            accountId: 'guest1',
            api: host,
            cacheDir: dir,
          );
          final surface = _ControlledRoomSurface();
          final page = await _Harness(
            source,
            publicVrm: service,
            roomSurface: surface,
          ).connect(tester) as _ControlledRoomSurface;
          page.say('enter-home', {'spaceId': 'alice'});
          await settle(tester);
          Map<String, Object?> resident() => _homeResident('friend')
            ..['publicVrm'] = {
              'ownerId': 'friend',
              'assetId': 'asset',
              'sha256': digest,
              'sizeBytes': bytes.length,
            };
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: 5, residents: [resident()]),
          );
          await settle(tester);
          for (
            var i = 0;
            i < 40 && !page.registered.keys.contains('$digest.glb');
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(page.registered.keys, contains('$digest.glb'));

          final oldClear = Completer<void>.sync();
          page.nextClearGate = oldClear;
          page.nextClearError = clearError;
          await tester.tap(find.byKey(const Key('street3d-exit-home')));
          await settle(tester);
          expect(
            page.pendingClear,
            same(oldClear),
            reason:
                'the old session clear is held before the new session starts',
          );
          page.say('enter-home', {'spaceId': 'alice'});
          await settle(tester);
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: 6, residents: [resident()]),
          );
          await settle(tester);
          for (
            var i = 0;
            i < 40 &&
                ((service.resolvesByOwner['friend'] ?? 0) < 2 ||
                    service.inFlightByOwner.containsKey('friend'));
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(service.resolvesByOwner['friend'], 2);
          expect(service.inFlightByOwner['friend'] ?? 0, 0);
          for (var i = 0; i < 5; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          oldClear.complete();
          // Always advance beyond the old completion before inspecting state;
          // an already-ready new registration must not mask a late old clear.
          for (var i = 0; i < 10; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          for (
            var i = 0;
            i < 60 && !page.registered.keys.contains('$digest.glb');
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(
            page.disposed,
            isFalse,
            reason:
                'an old clear completion must not dispose the current session',
          );
          expect(
            page.registered.keys,
            contains('$digest.glb'),
            reason: 'an old clear must not overwrite newer native registration',
          );
          await tester.pumpWidget(const SizedBox());
        },
      );
    }

    // ---- Room-file races: old work must never destroy a newer room session
    // on the same or a rebuilt surface. ----

    testWidgets(
      'an old resolution cannot touch a rebuilt surface before or after hello',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-old-resolve-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final chunks = _DelayedChunks()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..delayIndex = 1;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: chunks,
          cacheDir: dir,
        );
        final h = _Harness(source, publicVrm: service);
        final old = await h.connect(tester) as _RoomSurface;
        old.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && !chunks.started.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(chunks.started.isCompleted, isTrue);

        old.failuresIn.add(
          const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
        );
        await tester.pump();
        expect(old.disposed, isTrue);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const Key('street3d-retry')));
        await tester.pump();
        await tester.pump();
        expect(h.surfaces, hasLength(2));
        final fresh = h.surfaces.last as _RoomSurface;

        chunks.release.complete();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          File(service.roomPath(digest)).existsSync(),
          isFalse,
          reason: 'a cancelled old chunk must not commit after the rebuild',
        );
        expect(
          fresh.registered,
          isEmpty,
          reason: 'the old resolution must not register on the rebuilt surface',
        );

        fresh.say('hello', _hello);
        await tester.pump();
        fresh.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 60 &&
              (!fresh.registered.keys.contains('$digest.glb') ||
                  service.inFlightByOwner.containsKey('friend'));
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(fresh.registered.keys, contains('$digest.glb'));
        expect(service.resolvesByOwner['friend'], 2);
        expect(fresh.disposed, isFalse);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'retired models survive failure pause rebuild and a later version switch',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-retire-chain-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final v1Bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final v2Bytes = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final v3Bytes = Uint8List(VrmPublicLimits.chunkBytes + 3)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 3, 11);
        final v1Digest = vrmSha256Hex(v1Bytes);
        final v2Digest = vrmSha256Hex(v2Bytes);
        final v3Digest = vrmSha256Hex(v3Bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-v1'] = v1Bytes
          ..downloads['asset-v2'] = v2Bytes
          ..downloads['asset-v3'] = v3Bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final h = _Harness(source, publicVrm: service);
        final page = await h.connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident(String version, List<int> bytes) =>
            _homeResident('friend')
              ..['publicVrm'] = {
                'ownerId': 'friend',
                'assetId': 'asset-$version',
                'sha256': vrmSha256Hex(bytes),
                'sizeBytes': bytes.length,
              };
        var seq = 4;
        Future<void> frame(
          _RoomSurface surface,
          String version,
          List<int> bytes,
        ) async {
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: ++seq, residents: [resident(version, bytes)]),
          );
          await settle(tester);
        }

        Future<void> waitFor(_RoomSurface surface, String digest) async {
          for (
            var i = 0;
            i < 80 && !surface.registered.containsKey('$digest.glb');
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        Future<void> waitForRetired(String digest, String reason) async {
          for (
            var i = 0;
            i < 80 && File(service.roomPath(digest)).existsSync();
            i++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(
            File(service.roomPath(digest)).existsSync(),
            isFalse,
            reason: reason,
          );
        }

        await frame(page, 'v1', v1Bytes);
        await waitFor(page, v1Digest);
        expect(page.registered.keys, contains('$v1Digest.glb'));

        host.failOwners.add('friend');
        await frame(page, 'v2', v2Bytes);
        for (
          var i = 0;
          i < 40 && service.inFlightByOwner.containsKey('friend');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(service.resolvesByOwner['friend'], 2);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();

        page.failuresIn.add(
          const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const Key('street3d-retry')));
        await tester.pump();
        await tester.pump();
        final fresh = h.surfaces.last as _RoomSurface;
        fresh.say('hello', _hello);
        await tester.pump();
        fresh.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        host.failOwners.remove('friend');
        await frame(fresh, 'v2', v2Bytes);
        await waitFor(fresh, v2Digest);
        expect(fresh.registered.keys, contains('$v2Digest.glb'));
        await waitForRetired(
          v1Digest,
          'v1 retirement must survive v2 failure and surface rebuild',
        );

        await frame(fresh, 'v3', v3Bytes);
        await waitFor(fresh, v3Digest);
        expect(fresh.registered.keys, contains('$v3Digest.glb'));
        await waitForRetired(v2Digest, 'v2 must be retired after v3 succeeds');
        expect(File(service.roomPath(v1Digest)).existsSync(), isFalse);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a failed current clear blocks the registration queued behind it',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-clear-reg-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = FakePublicHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final h = _Harness(
          source,
          publicVrm: service,
          roomSurfaceFactory: () => _ControlledRoomSurface(),
        );
        final page = await h.connect(tester) as _ControlledRoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 40 && !page.registered.keys.contains('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registered.keys, contains('$digest.glb'));
        final registrationCallsBefore = page.registrationCalls;

        // Disconnect then recover: the recovery snapshot invalidates the ready
        // set and issues the mandatory native clear that fences old callbacks.
        final clearGate = Completer<void>.sync();
        page.nextClearGate = clearGate;
        page.nextClearError = StateError('current clear failed');
        source.homeSync.onConnectionLost();
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        expect(page.pendingClear, same(clearGate));

        // Let the same-reference revalidation finish while the clear is still
        // pending; its registration must queue behind the native clear.
        for (
          var i = 0;
          i < 40 && service.inFlightByOwner.containsKey('friend');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registrationCalls, registrationCallsBefore);
        clearGate.complete();
        for (var i = 0; i < 40 && !page.disposed; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.disposed, isTrue);
        expect(
          page.registrationCalls,
          registrationCallsBefore,
          reason: 'a failed current clear must block the queued registration',
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const Key('street3d-retry')), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const Key('street3d-retry')));
        await tester.pump();
        await tester.pump();
        expect(h.surfaces, hasLength(2));
        final fresh = h.surfaces.last as _ControlledRoomSurface;
        fresh.say('hello', _hello);
        await tester.pump();
        fresh.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 7, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 60 &&
              (!fresh.registered.keys.contains('$digest.glb') ||
                  service.inFlightByOwner.containsKey('friend'));
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(fresh.registered.keys, contains('$digest.glb'));
        expect(fresh.disposed, isFalse);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a stale exhausted-registration clear cannot destroy a newer registration',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['friend'] = const Street3DPerson(
          'Friend',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-exhausted-race-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = FakePublicHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
          roomSurfaceFactory: () => _ControlledRoomSurface(),
        ).connect(tester) as _ControlledRoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('friend')
          ..['publicVrm'] = {
            'ownerId': 'friend',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };

        // Start from a healthy registration so the failure below happens during
        // a recovery re-registration instead of the very first publish.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 40 && !page.registered.keys.contains('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registered.keys, contains('$digest.glb'));

        // Disconnect + recover: reauth invalidates the ready set, clears the
        // native files and re-resolves; make that re-registration fail all
        // three attempts so its onExhausted clear runs.
        page.nextRegistrationError = StateError('old registration failed');
        source.homeSync.onConnectionLost();
        await settle(tester);
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        for (var i = 0; i < 80 && page.registrationFailures < 1; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(page.registrationFailures, 1);
        final oldClear = Completer<void>.sync();
        page.nextClearGate = oldClear;
        page.nextClearError = StateError('old exhausted clear failed');
        for (var i = 0; i < 100 && page.pendingClear == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(page.pendingClear, same(oldClear));
        expect(page.registrationFailures, 3);
        final callsBeforeNewer = page.registrationCalls;

        // A newer registration (different resident set → republish) queues up
        // while the stale exhausted clear is still pending.
        page.nextRegistrationError = null;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 7,
            residents: [resident(), _homeResident('other')],
          ),
        );
        await settle(tester);
        expect(page.registrationCalls, callsBeforeNewer);
        expect(page.registered.keys, isNot(contains('$digest.glb')));
        oldClear.complete();
        for (
          var i = 0;
          i < 80 && !page.registered.keys.contains('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(page.registered.keys, contains('$digest.glb'));
        expect(page.disposed, isFalse);
        expect(
          page.registrationFailures,
          3,
          reason:
              'the newer registration must succeed, not repeat the old error',
        );
        expect(page.registrationCalls, greaterThanOrEqualTo(5));
        await tester.pumpWidget(const SizedBox());
      },
    );

    // ---- Two-owner isolation: another owner's reference change must never
    // reset A's refusals or exhausted budget (owner-scoped authorization). ----

    testWidgets(
      'other owner reference changes do not reset a denied or exhausted owner',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        source.street.people['b'] = const Street3DPerson(
          'B',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-two-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytesA = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final bytesB = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final digestA = vrmSha256Hex(bytesA);
        final digestB = vrmSha256Hex(bytesB);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-a'] = bytesA
          ..downloads['asset-b'] = bytesB;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resA({
          String? digest,
          String asset = 'asset-a',
          int? sizeBytes,
        }) => _homeResident('a')
          ..['publicVrm'] = {
            'ownerId': 'a',
            'assetId': asset,
            'sha256': digest ?? digestA,
            'sizeBytes': sizeBytes ?? bytesA.length,
          };
        Map<String, Object?> resB({
          String? digest,
          String asset = 'asset-b',
          int? sizeBytes,
        }) => _homeResident('b')
          ..['publicVrm'] = {
            'ownerId': 'b',
            'assetId': asset,
            'sha256': digest ?? digestB,
            'sizeBytes': sizeBytes ?? bytesB.length,
          };
        Future<void> waitFor(bool Function() done, {int rounds = 60}) async {
          for (var i = 0; i < rounds && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        int resolvesOf(String id) => service.resolvesByOwner[id] ?? 0;
        int tokensOf(String id) => service.tokensByOwner[id] ?? 0;
        int chunksOf(String id) => host.chunkRequestsByOwner[id] ?? 0;

        // HomeSyncController declares a stale freeze after 1.5s without a
        // frame; recovering from that freeze is a reconnect which legitimately
        // grants a new retry budget. Same-content keep-alive frames keep this
        // test on the "no reconnect" path it measures.
        var seq = 4;
        var residents = <Map<String, Object?>>[resA(), resB()];
        var doors = <Map<String, Object?>>[];
        Future<void> frame() async {
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: ++seq, residents: residents, doors: doors),
          );
          await settle(tester);
        }

        Future<void> pass(Duration fake, {int rounds = 20}) async {
          for (var i = 0; i < rounds; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(fake);
            await frame();
          }
        }

        // A fails with a host network failure (budget exhausted); B resolves fine.
        host.failOwners.add('a');
        await frame();
        for (
          var i = 0;
          i < 40 && !page.registered.keys.contains('$digestB.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (i % 10 == 9) await frame();
        }
        expect(resolvesOf('b'), greaterThanOrEqualTo(1));
        // Drive A's bounded retry budget to exhaustion (0.5s/1s/2s/4s).
        for (var i = 0; i < 120 && resolvesOf('a') < 5; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
          if (i % 10 == 9) await frame();
        }
        await pass(const Duration(milliseconds: 500));
        final exhaustedResolvesA = resolvesOf('a');
        final exhaustedTokensA = tokensOf('a');
        final exhaustedChunksA = chunksOf('a');
        expect(exhaustedResolvesA, greaterThanOrEqualTo(5));
        expect(service.inFlightByOwner['a'] ?? 0, 0);
        // Now change B's reference so that refsChanged fires while A's key stays:
        // A's exhausted/denied state must remain (zero new resolves/tokens/chunks).
        final bytesB2 = Uint8List(VrmPublicLimits.chunkBytes + 3)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 3, 11);
        final digestB2 = vrmSha256Hex(bytesB2);
        host.downloads['asset-b2'] = bytesB2;
        Map<String, Object?> resB2() => resB(
          digest: digestB2,
          asset: 'asset-b2',
          sizeBytes: bytesB2.length,
        );
        residents = [resA(), resB2()];
        doors = [
          {'doorId': 'front', 'state': 'closed', 'revision': 2},
        ];
        await frame();
        // The retired digest deletion is real file I/O after B's successful
        // download; wait for the resulting native registration instead of a
        // wall-clock guess that can finish one microtask early.
        await waitFor(() => page.registered.keys.contains('$digestB2.glb'));
        await pass(const Duration(milliseconds: 500));
        expect(
          resolvesOf('a'),
          exhaustedResolvesA,
          reason: 'B reference change must not reset A exhausted budget',
        );
        expect(
          tokensOf('a'),
          exhaustedTokensA,
          reason: 'B reference change must not create a new token for A',
        );
        expect(
          chunksOf('a'),
          exhaustedChunksA,
          reason: 'B reference change must not request chunks for A',
        );
        expect(service.inFlightByOwner['a'] ?? 0, 0);
        expect(
          resolvesOf('b'),
          greaterThanOrEqualTo(2),
          reason: 'B resolves its new reference',
        );
        expect(page.registered.keys, contains('$digestB2.glb'));

        // Join/leave/reorder/door-only/same-signature frames and pause/resume are
        // all unrelated to A's authorization and must retain its exhausted state.
        for (final step
            in <(List<Map<String, Object?>>, List<Map<String, Object?>>)>[
              (
                [resA()],
                [
                  {'doorId': 'front', 'state': 'open', 'revision': 3},
                ],
              ),
              (
                [resB2(), resA()],
                [
                  {'doorId': 'front', 'state': 'closed', 'revision': 4},
                ],
              ),
              ([resA(), resB2()], doors),
              ([resA(), resB2()], []),
            ]) {
          residents = step.$1;
          doors = step.$2;
          await frame();
          await tester.pump(const Duration(seconds: 1));
          expect(resolvesOf('a'), exhaustedResolvesA);
          expect(tokensOf('a'), exhaustedTokensA);
          expect(chunksOf('a'), exhaustedChunksA);
          expect(service.inFlightByOwner['a'] ?? 0, 0);
        }
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await pass(const Duration(milliseconds: 500));
        expect(
          resolvesOf('a'),
          exhaustedResolvesA,
          reason: 'pause/resume after exhaustion must not replenish budget',
        );
        expect(tokensOf('a'), exhaustedTokensA);
        expect(chunksOf('a'), exhaustedChunksA);
        expect(service.inFlightByOwner['a'] ?? 0, 0);

        // A's own new reference is a valid budget reset; B remains registered.
        final bytesA2 = Uint8List(VrmPublicLimits.chunkBytes + 4)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 4, 13);
        final digestA2 = vrmSha256Hex(bytesA2);
        host.failOwners.remove('a');
        host.downloads['asset-a2'] = bytesA2;
        residents = [
          resA(digest: digestA2, asset: 'asset-a2', sizeBytes: bytesA2.length),
          resB2(),
        ];
        doors = [];
        await frame();
        await waitFor(() => page.registered.keys.contains('$digestA2.glb'));
        expect(resolvesOf('a'), exhaustedResolvesA + 1);
        expect(tokensOf('a'), exhaustedTokensA + 1);
        expect(chunksOf('a'), greaterThan(exhaustedChunksA));
        expect(page.registered.keys, contains('$digestB2.glb'));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'replacing one owner preserves another owner\'s identical model',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        source.street.people['b'] = const Street3DPerson(
          'B',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-shared-digest-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final sharedBytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final nextBytes = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final sharedDigest = vrmSha256Hex(sharedBytes);
        final nextDigest = vrmSha256Hex(nextBytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-a'] = sharedBytes
          ..downloads['asset-b'] = sharedBytes
          ..downloads['asset-a2'] = nextBytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident(
          String id, {
          required String asset,
          required String digest,
          required int sizeBytes,
        }) => _homeResident(id)
          ..['publicVrm'] = {
            'ownerId': id,
            'assetId': asset,
            'sha256': digest,
            'sizeBytes': sizeBytes,
          };
        Map<String, Object?> a({bool next = false}) => resident(
          'a',
          asset: next ? 'asset-a2' : 'asset-a',
          digest: next ? nextDigest : sharedDigest,
          sizeBytes: next ? nextBytes.length : sharedBytes.length,
        );
        Map<String, Object?> b() => resident(
          'b',
          asset: 'asset-b',
          digest: sharedDigest,
          sizeBytes: sharedBytes.length,
        );
        var seq = 4;
        Future<void> frame(List<Map<String, Object?>> residents) async {
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: ++seq, residents: residents),
          );
          await settle(tester);
        }

        Future<void> waitFor(bool Function() done) async {
          for (var i = 0; i < 80 && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await frame([a(), b()]);
        await waitFor(
          () =>
              page.registered.containsKey('$sharedDigest.glb') &&
              !service.inFlightByOwner.containsKey('a') &&
              !service.inFlightByOwner.containsKey('b'),
        );
        expect(page.registered, {
          '$sharedDigest.glb': service.roomPath(sharedDigest),
        });

        await frame([a(next: true), b()]);
        await waitFor(() => page.registered.containsKey('$nextDigest.glb'));
        expect(
          File(service.roomPath(sharedDigest)).existsSync(),
          isTrue,
          reason: 'A replacing its version must not delete B\'s shared GLB',
        );
        expect(page.registered.keys, contains('$sharedDigest.glb'));
        expect(page.registered.keys, contains('$nextDigest.glb'));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a missing owner keeps its budget and another owner\'s shared GLB',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        source.street.people['b'] = const Street3DPerson(
          'B',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-missing-shared-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final sharedBytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final sharedDigest = vrmSha256Hex(sharedBytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-a'] = sharedBytes
          ..downloads['asset-b'] = sharedBytes
          ..downloads['asset-a-again'] = sharedBytes
          ..downloads['asset-a-fail'] = sharedBytes;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final page = await _Harness(
          source,
          publicVrm: service,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident(String id, String asset) =>
            _homeResident(id)
              ..['publicVrm'] = {
                'ownerId': id,
                'assetId': asset,
                'sha256': sharedDigest,
                'sizeBytes': sharedBytes.length,
              };
        var seq = 4;
        var residents = <Map<String, Object?>>[
          resident('a', 'asset-a'),
          resident('b', 'asset-b'),
        ];
        Future<void> frame(List<Map<String, Object?>> next) async {
          residents = next;
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: ++seq, residents: residents),
          );
          await settle(tester);
        }

        Future<void> waitFor(bool Function() done) async {
          for (var i = 0; i < 120 && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        Future<void> drive() async {
          for (var i = 0; i < 120; i++) {
            source.homeSync.acceptSnapshot(
              _homeSnapshot(seq: ++seq, residents: residents),
            );
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await frame(residents);
        await waitFor(
          () =>
              page.registered.containsKey('$sharedDigest.glb') &&
              !service.inFlightByOwner.containsKey('a') &&
              !service.inFlightByOwner.containsKey('b'),
        );
        // Force A to be the last cache writer while B remains ready on the
        // same content digest, matching the owner A purge danger.
        await tester.runAsync(() => service.forgetCachedModel(sharedDigest));
        final aAgain = resident('a', 'asset-a-again');
        await frame([aAgain, resident('b', 'asset-b')]);
        await waitFor(
          () =>
              (service.resolvesByOwner['a'] ?? 0) >= 2 &&
              !service.inFlightByOwner.containsKey('a'),
        );
        expect(File(service.roomPath(sharedDigest)).existsSync(), isTrue);
        expect(page.registered.keys, contains('$sharedDigest.glb'));

        // One failed probe leaves A's reference in _roomKeys with one attempt
        // already consumed, while B is still current and ready.
        host.failOwners.add('a');
        final aFail = resident('a', 'asset-a-fail');
        await frame([aFail, resident('b', 'asset-b')]);
        await waitFor(
          () =>
              (service.resolvesByOwner['a'] ?? 0) >= 3 &&
              !service.inFlightByOwner.containsKey('a'),
        );
        final firstFailureResolves = service.resolvesByOwner['a'] ?? 0;
        expect(page.registered.keys, contains('$sharedDigest.glb'));

        await frame([resident('b', 'asset-b')]);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(
          File(service.roomPath(sharedDigest)).existsSync(),
          isTrue,
          reason: 'A disappearing must not purge B\'s shared current GLB',
        );

        // Replay A's same reference. Its one consumed attempt must remain
        // spent: only four bounded attempts may follow, not a fresh five.
        await frame([aFail, resident('b', 'asset-b')]);
        await drive();
        expect(
          service.resolvesByOwner['a'],
          firstFailureResolves + 4,
          reason: 'an old reference replay must not replenish the budget',
        );
        expect(File(service.roomPath(sharedDigest)).existsSync(), isTrue);
        expect(page.registered.keys, contains('$sharedDigest.glb'));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('other owner changes preserve host denial until a new grant', (
      tester,
    ) async {
      final source = sourceWithEntry(doors: const [], epoch: 'ep1');
      source.street.people['a'] = const Street3DPerson(
        'A',
        Street3DRole.friend,
      );
      source.street.people['b'] = const Street3DPerson(
        'B',
        Street3DRole.friend,
      );
      final dir = Directory.systemTemp.createTempSync('w7-deny2-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final bytesA = Uint8List(VrmPublicLimits.chunkBytes + 1)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
      final bytesB = Uint8List(VrmPublicLimits.chunkBytes + 2)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
      final digestA = vrmSha256Hex(bytesA);
      final digestB = vrmSha256Hex(bytesB);
      final host = _PerOwnerHost()
        ..serveChunks = true
        ..downloads['asset-a'] = bytesA
        ..downloads['asset-b'] = bytesB;
      final service = _CountingVrmService(
        accountId: 'guest1',
        api: host,
        cacheDir: dir,
      );
      var friendState = FriendState.none;
      final page = await _Harness(
        source,
        publicVrm: service,
        hostFriendState: (id) async => friendState,
      ).connect(tester) as _RoomSurface;
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      Map<String, Object?> resA() => _homeResident('a')
        ..['publicVrm'] = {
          'ownerId': 'a',
          'assetId': 'asset-a',
          'sha256': digestA,
          'sizeBytes': bytesA.length,
        };
      Map<String, Object?> resB({
        String? digest,
        String asset = 'asset-b',
        int? sizeBytes,
      }) => _homeResident('b')
        ..['publicVrm'] = {
          'ownerId': 'b',
          'assetId': asset,
          'sha256': digest ?? digestB,
          'sizeBytes': sizeBytes ?? bytesB.length,
        };
      Future<void> waitFor(bool Function() done, {int rounds = 60}) async {
        for (var i = 0; i < rounds && !done(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      int resolvesOf(String id) => service.resolvesByOwner[id] ?? 0;
      int tokensOf(String id) => service.tokensByOwner[id] ?? 0;
      int chunksOf(String id) => host.chunkRequestsByOwner[id] ?? 0;

      // Host explicitly refuses A: chunk 404 + no legacy asset is a real
      // not-friend result from PublicVrmService, while B resolves normally.
      host.denyOwners.add('a');
      source.homeSync.acceptSnapshot(
        _homeSnapshot(seq: 5, residents: [resA(), resB()]),
      );
      await settle(tester);
      await waitFor(
        () =>
            page.registered.keys.contains('$digestB.glb') &&
            resolvesOf('a') == 1 &&
            !service.inFlightByOwner.containsKey('a'),
      );
      final deniedResolvesA = resolvesOf('a');
      final deniedTokensA = tokensOf('a');
      final deniedChunksA = chunksOf('a');
      expect(deniedResolvesA, 1, reason: 'denied owner resolved once');
      expect(service.inFlightByOwner['a'] ?? 0, 0);
      // B reference change (refsChanged) while A stays referenced.
      final bytesB2 = Uint8List(VrmPublicLimits.chunkBytes + 3)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 3, 11);
      final digestB2 = vrmSha256Hex(bytesB2);
      host.downloads['asset-b2'] = bytesB2;
      source.homeSync.acceptSnapshot(
        _homeSnapshot(
          seq: 6,
          residents: [
            resA(),
            resB(
              digest: digestB2,
              asset: 'asset-b2',
              sizeBytes: bytesB2.length,
            ),
          ],
          doors: const [
            {'doorId': 'front', 'state': 'closed', 'revision': 2},
          ],
        ),
      );
      await settle(tester);
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(
        resolvesOf('a'),
        deniedResolvesA,
        reason: 'B reference change must not reset A denied state',
      );
      expect(tokensOf('a'), deniedTokensA);
      expect(chunksOf('a'), deniedChunksA);
      expect(service.inFlightByOwner['a'] ?? 0, 0);
      expect(resolvesOf('b'), greaterThanOrEqualTo(2));
      expect(page.registered.keys, contains('$digestB2.glb'));

      // A different model reference is not a new authorization after explicit
      // refusal, so it must remain hidden without another resolve/chunk request.
      final bytesA2 = Uint8List(VrmPublicLimits.chunkBytes + 4)
        ..fillRange(0, VrmPublicLimits.chunkBytes + 4, 13);
      final digestA2 = vrmSha256Hex(bytesA2);
      host.downloads['asset-a2'] = bytesA2;
      Map<String, Object?> resA2() => _homeResident('a')
        ..['publicVrm'] = {
          'ownerId': 'a',
          'assetId': 'asset-a2',
          'sha256': digestA2,
          'sizeBytes': bytesA2.length,
        };
      source.homeSync.acceptSnapshot(
        _homeSnapshot(
          seq: 7,
          residents: [
            resA2(),
            resB(
              digest: digestB2,
              asset: 'asset-b2',
              sizeBytes: bytesB2.length,
            ),
          ],
        ),
      );
      await settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(resolvesOf('a'), deniedResolvesA);
      expect(tokensOf('a'), deniedTokensA);
      expect(chunksOf('a'), deniedChunksA);
      expect(page.registered.keys, isNot(contains('$digestA2.glb')));

      // Only a production friend-route transition permits the same new
      // reference to resolve; a manual service restore does not unlock A.
      host.denyOwners.remove('a');
      await tester.runAsync(() => service.restoreFriend('a'));
      source.homeSync.acceptSnapshot(
        _homeSnapshot(
          seq: 8,
          residents: [
            resA2(),
            resB(
              digest: digestB2,
              asset: 'asset-b2',
              sizeBytes: bytesB2.length,
            ),
          ],
        ),
      );
      await settle(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(
        resolvesOf('a'),
        deniedResolvesA,
        reason: 'a manual service restore is not a production host grant',
      );
      expect(tokensOf('a'), deniedTokensA);
      expect(chunksOf('a'), deniedChunksA);

      friendState = FriendState.friends;
      source.homeSync.acceptSnapshot(
        _homeSnapshot(
          seq: 9,
          residents: [
            resA2(),
            resB(
              digest: digestB2,
              asset: 'asset-b2',
              sizeBytes: bytesB2.length,
            ),
          ],
        ),
      );
      await settle(tester);
      await waitFor(() => page.registered.keys.contains('$digestA2.glb'));
      expect(resolvesOf('a'), deniedResolvesA + 1);
      expect(tokensOf('a'), deniedTokensA + 1);
      expect(chunksOf('a'), greaterThan(deniedChunksA));
      expect(service.inFlightByOwner['a'] ?? 0, 0);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'local block has zero requests across other owner changes until restore',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        source.street.people['b'] = const Street3DPerson(
          'B',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-local-deny-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytesA = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final bytesB = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final digestA = vrmSha256Hex(bytesA);
        final digestB = vrmSha256Hex(bytesB);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-a'] = bytesA
          ..downloads['asset-b'] = bytesB;
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        var friendState = FriendState.friends;
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: (id) async => friendState,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resA() => _homeResident('a')
          ..['publicVrm'] = {
            'ownerId': 'a',
            'assetId': 'asset-a',
            'sha256': digestA,
            'sizeBytes': bytesA.length,
          };
        Map<String, Object?> resB({
          String? digest,
          String asset = 'asset-b',
          int? sizeBytes,
        }) => _homeResident('b')
          ..['publicVrm'] = {
            'ownerId': 'b',
            'assetId': asset,
            'sha256': digest ?? digestB,
            'sizeBytes': sizeBytes ?? bytesB.length,
          };
        Future<void> waitFor(bool Function() done, {int rounds = 60}) async {
          for (var i = 0; i < rounds && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        int resolvesOf(String id) => service.resolvesByOwner[id] ?? 0;
        int tokensOf(String id) => service.tokensByOwner[id] ?? 0;
        int chunksOf(String id) => host.chunkRequestsByOwner[id] ?? 0;

        await tester.runAsync(() => service.blockOwner('a'));
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resA(), resB()]),
        );
        await settle(tester);
        await waitFor(() => page.registered.keys.contains('$digestB.glb'));
        expect(resolvesOf('a'), 0);
        expect(tokensOf('a'), 0);
        expect(chunksOf('a'), 0);

        final bytesB2 = Uint8List(VrmPublicLimits.chunkBytes + 3)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 3, 11);
        final digestB2 = vrmSha256Hex(bytesB2);
        host.downloads['asset-b2'] = bytesB2;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 6,
            residents: [
              resB(
                digest: digestB2,
                asset: 'asset-b2',
                sizeBytes: bytesB2.length,
              ),
              resA(),
            ],
          ),
        );
        await settle(tester);
        await waitFor(() => page.registered.keys.contains('$digestB2.glb'));
        await tester.pump(const Duration(seconds: 2));
        expect(resolvesOf('a'), 0);
        expect(tokensOf('a'), 0);
        expect(chunksOf('a'), 0);
        expect(service.inFlightByOwner['a'] ?? 0, 0);

        // Unblocking by itself is only a local service epoch, not a new
        // production friend grant. The unchanged A reference stays hidden until
        // the production friend route observes none -> friends.
        await tester.runAsync(() => service.unblockOwner('a'));
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 7,
            residents: [
              resA(),
              resB(
                digest: digestB2,
                asset: 'asset-b2',
                sizeBytes: bytesB2.length,
              ),
            ],
          ),
        );
        await settle(tester);
        await tester.pump(const Duration(seconds: 2));
        expect(resolvesOf('a'), 0);
        expect(tokensOf('a'), 0);
        expect(chunksOf('a'), 0);

        friendState = FriendState.none;
        await tester.pump(const Duration(seconds: 2));
        friendState = FriendState.friends;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 8,
            residents: [
              resA(),
              resB(
                digest: digestB2,
                asset: 'asset-b2',
                sizeBytes: bytesB2.length,
              ),
            ],
          ),
        );
        await settle(tester);
        await waitFor(() => page.registered.keys.contains('$digestA.glb'));
        expect(resolvesOf('a'), 1);
        expect(tokensOf('a'), 1);
        expect(chunksOf('a'), greaterThan(0));
        expect(service.inFlightByOwner['a'] ?? 0, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('host denial re-arms after home re-entry and surface rebuild', (
      tester,
    ) async {
      for (final mode in ['reentry', 'rebuild']) {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-rearm-deny-');
        addTearDown(() {
          unawaited(
            Zone.root.run(() async {
              for (var i = 0; i < 50; i++) {
                try {
                  await dir.delete(recursive: true);
                  return;
                } on PathAccessException {
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                }
              }
            }),
          );
        });
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..denyOwners.add('a');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        var friendState = FriendState.friends;
        var routeCalls = 0;
        final h = _Harness(
          source,
          publicVrm: service,
          hostFriendState: (id) async {
            routeCalls++;
            return friendState;
          },
        );
        final page = await h.connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('a')
          ..['publicVrm'] = {
            'ownerId': 'a',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 60 &&
              (routeCalls == 0 ||
                  (service.resolvesByOwner['a'] ?? 0) < 1 ||
                  service.inFlightByOwner.containsKey('a'));
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        expect(routeCalls, greaterThan(0));
        expect(service.resolvesByOwner['a'], 1);
        expect(page.registered, isEmpty);
        host.denyOwners.remove('a');

        var current = page;
        if (mode == 'reentry') {
          await tester.tap(find.byKey(const Key('street3d-exit-home')));
          await settle(tester);
          page.say('enter-home', {'spaceId': 'alice'});
          await settle(tester);
        } else {
          page.failuresIn.add(
            const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.byKey(const Key('street3d-retry')));
          await tester.pump();
          await tester.pump();
          expect(h.surfaces, hasLength(2));
          current = h.surfaces.last as _RoomSurface;
          current.say('hello', _hello);
          await tester.pump();
          current.say('enter-home', {'spaceId': 'alice'});
          await settle(tester);
        }
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 80 && !current.registered.containsKey('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          current.registered.keys,
          contains('$digest.glb'),
          reason: '$mode must re-arm missing→reappearing with trusted friends',
        );
        expect(service.resolvesByOwner['a'], 2);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets(
      'an exhausted owner resets its budget for a new reference after rebuild',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-reattach-ref-');
        addTearDown(() {
          unawaited(
            Zone.root.run(() async {
              for (var i = 0; i < 50; i++) {
                try {
                  await dir.delete(recursive: true);
                  return;
                } on PathAccessException {
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                }
              }
            }),
          );
        });
        final v1Bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final v2Bytes = Uint8List(VrmPublicLimits.chunkBytes + 2)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 2, 9);
        final v1Digest = vrmSha256Hex(v1Bytes);
        final v2Digest = vrmSha256Hex(v2Bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset-v1'] = v1Bytes
          ..downloads['asset-v2'] = v2Bytes
          ..failOwners.add('a');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        final h = _Harness(source, publicVrm: service);
        final page = await h.connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident(String asset, List<int> bytes) =>
            _homeResident('a')
              ..['publicVrm'] = {
                'ownerId': 'a',
                'assetId': asset,
                'sha256': vrmSha256Hex(bytes),
                'sizeBytes': bytes.length,
              };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident('asset-v1', v1Bytes)]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 120 &&
              ((service.resolvesByOwner['a'] ?? 0) < 5 ||
                  service.inFlightByOwner.containsKey('a'));
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pump(const Duration(milliseconds: 500));
        expect(service.resolvesByOwner['a'], 5);
        expect(page.registered, isEmpty);

        page.failuresIn.add(
          const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const Key('street3d-retry')));
        await tester.pump();
        await tester.pump();
        final fresh = h.surfaces.last as _RoomSurface;
        fresh.say('hello', _hello);
        await tester.pump();
        fresh.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        host.failOwners.remove('a');
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident('asset-v2', v2Bytes)]),
        );
        await settle(tester);
        for (
          var i = 0;
          i < 80 && !fresh.registered.containsKey('$v2Digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          fresh.registered.keys,
          contains('$v2Digest.glb'),
          reason:
              'a new reference after rebuild must reset the old gave-up state',
        );
        expect(service.resolvesByOwner['a'], 6);
        expect(File(service.roomPath(v1Digest)).existsSync(), isFalse);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a movement snapshot during a friend poll does not starve the grant',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-move-poll-');
        addTearDown(() {
          unawaited(
            Zone.root.run(() async {
              for (var i = 0; i < 50; i++) {
                try {
                  await dir.delete(recursive: true);
                  return;
                } on PathAccessException {
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                }
              }
            }),
          );
        });
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..denyOwners.add('a');
        final service = _GrantGateService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        addTearDown(() {
          if (!service.releaseGrant.isCompleted) {
            service.releaseGrant.complete();
          }
        });
        var friendState = FriendState.none;
        var routeCalls = 0;
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: (id) async {
            routeCalls++;
            return friendState;
          },
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident({required double x}) =>
            _homeResident('a', x: x)
              ..['publicVrm'] = {
                'ownerId': 'a',
                'assetId': 'asset',
                'sha256': digest,
                'sizeBytes': bytes.length,
              };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident(x: 1)]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && routeCalls == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(routeCalls, greaterThan(0));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();

        host.denyOwners.remove('a');
        friendState = FriendState.friends;
        await tester.pump(const Duration(milliseconds: 500));
        for (var i = 0; i < 40 && !service.grantStarted.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(service.grantStarted.isCompleted, isTrue);

        // Movement changes the resident body/signature only: a new _home
        // snapshot is created in the same room session.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident(x: 2)]),
        );
        await settle(tester);
        service.releaseGrant.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        for (
          var i = 0;
          i < 80 && !page.registered.containsKey('$digest.glb');
          i++
        ) {
          // _persistRevocations writes a real file; let real I/O complete
          // between fake-async pumps before asserting the registration.
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          page.registered.keys,
          contains('$digest.glb'),
          reason: 'movement must not invalidate a same-session route grant',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'an already revoked owner can reauthorize after a trusted friend grant',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-revoked-reauth-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..denyOwners.add('a');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        await tester.runAsync(() => service.revokeFriend('a'));
        final generationBefore = service.authorizationGeneration('a');
        var friendState = FriendState.none;
        var routeCalls = 0;
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: (id) async {
            routeCalls++;
            return friendState;
          },
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        final resident = _homeResident('a')
          ..['publicVrm'] = {
            'ownerId': 'a',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident]),
        );
        await settle(tester);
        for (var i = 0; i < 40 && routeCalls == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(routeCalls, greaterThan(0));
        expect(service.resolvesByOwner['a'] ?? 0, 0);

        host.denyOwners.remove('a');
        friendState = FriendState.friends;
        await tester.pump(const Duration(milliseconds: 500));
        for (
          var i = 0;
          i < 60 && !page.registered.containsKey('$digest.glb');
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          page.registered.keys,
          contains('$digest.glb'),
          reason: 'an initial revocation is not a newer revoke during the poll',
        );
        expect(
          service.authorizationGeneration('a'),
          greaterThan(generationBefore),
        );
        expect(service.resolvesByOwner['a'], 1);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'stale friend-route grants cannot cross revoke pause or surface rebuild',
      (tester) async {
        for (final mode in ['revoke', 'pause', 'detach']) {
          final source = sourceWithEntry(doors: const [], epoch: 'ep1');
          source.street.people['a'] = const Street3DPerson(
            'A',
            Street3DRole.friend,
          );
          final dir = Directory.systemTemp.createTempSync('w7-stale-grant-');
          addTearDown(() {
            unawaited(
              Zone.root.run(() async {
                for (var i = 0; i < 50; i++) {
                  try {
                    await dir.delete(recursive: true);
                    return;
                  } on PathAccessException {
                    await Future<void>.delayed(
                      const Duration(milliseconds: 10),
                    );
                  }
                }
              }),
            );
          });
          final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
            ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
          final digest = vrmSha256Hex(bytes);
          final host = _PerOwnerHost()
            ..serveChunks = true
            ..downloads['asset'] = bytes
            ..denyOwners.add('a');
          final service = _GrantGateService(
            accountId: 'guest1',
            api: host,
            cacheDir: dir,
          );
          addTearDown(() {
            if (!service.releaseGrant.isCompleted) {
              service.releaseGrant.complete();
            }
          });
          var friendState = FriendState.none;
          var routeCalls = 0;
          final h = _Harness(
            source,
            publicVrm: service,
            hostFriendState: (id) async {
              routeCalls++;
              return friendState;
            },
          );
          final page = await h.connect(tester) as _RoomSurface;
          page.say('enter-home', {'spaceId': 'alice'});
          await settle(tester);
          final resident = _homeResident('a')
            ..['publicVrm'] = {
              'ownerId': 'a',
              'assetId': 'asset',
              'sha256': digest,
              'sizeBytes': bytes.length,
            };
          source.homeSync.acceptSnapshot(
            _homeSnapshot(seq: 5, residents: [resident]),
          );
          await settle(tester);
          for (var i = 0; i < 40 && routeCalls == 0; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(routeCalls, greaterThan(0));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          expect(service.authorizationGeneration('a'), 0);
          expect(service.grantStarted.isCompleted, isFalse);

          // The second route observation is none→friends. Its real service
          // confirmation is held before any state mutation.
          friendState = FriendState.friends;
          await tester.pump(const Duration(milliseconds: 500));
          for (var i = 0; i < 40 && !service.grantStarted.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(service.grantStarted.isCompleted, isTrue);

          var current = page;
          if (mode == 'revoke') {
            await tester.runAsync(() async {
              await service.revokeFriend('a');
              // A duplicate revocation must still invalidate a grant which
              // already captured the pre-revoke authorization generation.
              await service.revokeFriend('a');
            });
          } else if (mode == 'pause') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.paused,
            );
            await tester.pump();
          } else {
            page.failuresIn.add(
              const Street3DSurfaceFailure(Street3DSurfaceFailureKind.crashed),
            );
            await tester.pump();
            expect(page.disposed, isTrue);
            await tester.pump(const Duration(milliseconds: 300));
            await tester.tap(find.byKey(const Key('street3d-retry')));
            await tester.pump();
            await tester.pump();
            expect(h.surfaces, hasLength(2));
            current = h.surfaces.last as _RoomSurface;
            current.say('hello', _hello);
            await tester.pump();
            current.say('enter-home', {'spaceId': 'alice'});
            await settle(tester);
            source.homeSync.acceptSnapshot(
              _homeSnapshot(seq: 6, residents: [resident]),
            );
            await settle(tester);
          }

          final generationAfterInvalidation = service.authorizationGeneration(
            'a',
          );
          service.releaseGrant.complete();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (mode == 'pause') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
            await tester.pump(const Duration(milliseconds: 500));
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump();
          }
          if (mode == 'revoke') {
            expect(
              service.authorizationGeneration('a'),
              generationAfterInvalidation,
              reason: 'revoke must conditionally reject the captured grant',
            );
          }
          expect(
            host.chunkRequestsByOwner['a'] ?? 0,
            1,
            reason: '$mode must not publish a stale grant into a new request',
          );
          expect(current.registered, isEmpty);
          await tester.pumpWidget(const SizedBox());
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
        }
      },
    );

    testWidgets(
      'production friend-route transitions gate room model reauthorization',
      (tester) async {
        final source = sourceWithEntry(doors: const [], epoch: 'ep1');
        source.street.people['a'] = const Street3DPerson(
          'A',
          Street3DRole.friend,
        );
        final dir = Directory.systemTemp.createTempSync('w7-friend-http-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final bytes = Uint8List(VrmPublicLimits.chunkBytes + 1)
          ..fillRange(0, VrmPublicLimits.chunkBytes + 1, 7);
        final digest = vrmSha256Hex(bytes);
        final host = _PerOwnerHost()
          ..serveChunks = true
          ..downloads['asset'] = bytes
          ..denyOwners.add('a');
        final service = _CountingVrmService(
          accountId: 'guest1',
          api: host,
          cacheDir: dir,
        );
        var friendState = FriendState.none;
        final friendRequests = <String>[];
        final friendHeaders = <String?>[];
        final friendMethods = <String>[];
        final expectedPath = Routes.friendState.replaceFirst(
          '{accountId}',
          'a',
        );
        final server =
            await tester.runAsync(
              () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
            ) ??
            (await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
        addTearDown(server.close);
        final subscription = server.listen((request) async {
          friendRequests.add(request.uri.path);
          friendHeaders.add(
            request.headers.value(HttpHeaders.authorizationHeader),
          );
          friendMethods.add(request.method);
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'state': friendState.wire}));
          await request.response.close();
        });
        addTearDown(subscription.cancel);
        final api = HttpOverrides.runZoned(
          () => FriendsApi(
            HostConnection(
              Uri.parse('http://127.0.0.1:${server.port}'),
              'w7-token',
            ),
          ),
          createHttpClient: (context) =>
              _RealHttpOverrides().createHttpClient(context),
        );
        addTearDown(api.connection.client.close);
        final page = await _Harness(
          source,
          publicVrm: service,
          hostFriendState: api.state,
        ).connect(tester) as _RoomSurface;
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        Map<String, Object?> resident() => _homeResident('a')
          ..['publicVrm'] = {
            'ownerId': 'a',
            'assetId': 'asset',
            'sha256': digest,
            'sizeBytes': bytes.length,
          };
        Map<String, Object?> residentWithoutModel() => _homeResident('a');
        Future<void> waitFor(bool Function() done, {int rounds = 80}) async {
          for (var i = 0; i < rounds && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        Future<void> drive({int rounds = 20}) async {
          for (var i = 0; i < rounds; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump(const Duration(milliseconds: 150));
          }
        }

        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, residents: [resident()]),
        );
        await settle(tester);
        await waitFor(
          () =>
              (service.resolvesByOwner['a'] ?? 0) == 1 &&
              !service.inFlightByOwner.containsKey('a'),
        );
        final deniedResolves = service.resolvesByOwner['a'] ?? 0;
        final deniedTokens = service.tokensByOwner['a'] ?? 0;
        final deniedChunks = host.chunkRequestsByOwner['a'] ?? 0;
        expect(page.registered.keys, isNot(contains('$digest.glb')));

        // A manual service restore and a redelivered old room frame are not
        // production grants: the friend route still says none.
        await tester.runAsync(() => service.restoreFriend('a'));
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 6, residents: [resident()]),
        );
        await settle(tester);
        await drive();
        expect(service.resolvesByOwner['a'], deniedResolves);
        expect(page.registered.keys, isNot(contains('$digest.glb')));

        // Sharing disappears; even a friend-route transition while it is still
        // absent must not resolve anything.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 7, residents: [residentWithoutModel()]),
        );
        await settle(tester);
        friendState = FriendState.friends;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 8, residents: [residentWithoutModel()]),
        );
        await settle(tester);
        await drive();
        expect(service.resolvesByOwner['a'], deniedResolves);
        expect(host.chunkRequestsByOwner['a'], deniedChunks);

        // Sharing reopens with the same reference; the friend route is friends,
        // so the screen confirms once and reauthorizes exactly one resolution.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 9, residents: [resident()]),
        );
        await settle(tester);
        await waitFor(
          () =>
              page.registered.keys.contains('$digest.glb') &&
              !service.inFlightByOwner.containsKey('a'),
        );
        final grantedResolves = service.resolvesByOwner['a'] ?? 0;
        expect(grantedResolves, deniedResolves + 1);
        expect(service.tokensByOwner['a'] ?? 0, greaterThan(deniedTokens));
        expect(host.chunkRequestsByOwner['a'], greaterThan(deniedChunks));
        expect(
          friendRequests,
          isNotEmpty,
          reason: 'the real loopback friend route must be exercised',
        );
        expect(friendRequests, everyElement(expectedPath));
        expect(friendMethods, everyElement('GET'));
        expect(friendHeaders, everyElement('Bearer w7-token'));
        expect(service.inFlightByOwner['a'] ?? 0, 0);

        // The production route cannot override a local block, and the local
        // unblock alone does not authorize the old read.
        await tester.runAsync(() => service.blockOwner('a'));
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 10, residents: [resident()]),
        );
        await settle(tester);
        await drive();
        expect(service.resolvesByOwner['a'], grantedResolves);

        await tester.runAsync(() => service.unblockOwner('a'));
        friendState = FriendState.none;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 11, residents: [resident()]),
        );
        await settle(tester);
        await drive();
        expect(service.resolvesByOwner['a'], grantedResolves);

        friendState = FriendState.friends;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 12, residents: [resident()]),
        );
        await settle(tester);
        await waitFor(
          () =>
              (service.resolvesByOwner['a'] ?? 0) > grantedResolves &&
              !service.inFlightByOwner.containsKey('a'),
        );
        expect(service.resolvesByOwner['a'], grantedResolves + 1);
        expect(service.inFlightByOwner['a'] ?? 0, 0);
        expect(friendRequests.length, greaterThan(1));
        await tester.pumpWidget(const SizedBox());
        // Let any in-flight friend-route poll finish and cancel its timeout
        // before flutter_test verifies there are no pending timers.
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      },
    );

    testWidgets(
      'home snapshots forward changed doors/residents and stale revisions never regress',
      (tester) async {
        final source = sourceWithEntry(
          doors: const [
            WorldDoorState(doorId: 'front', state: 'open', revision: 3),
          ],
        );
        // Own AI known to the street: the page only renders self/own_ai.
        source.street.people['ai-1'] = const Street3DPerson(
          '小鲸',
          Street3DRole.ownAi,
        );
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(page.payloads('door-state'), [
          {'doorId': 'front', 'state': 'open', 'revision': 3},
        ]);

        // Newer snapshot: door closes with revision 4 and an AI enters the home.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 4},
            ],
            residents: [_homeResident('ai-1', cellId: 'living')],
          ),
        );
        await settle(tester);
        expect(page.payloads('door-state').last, {
          'doorId': 'front',
          'state': 'closed',
          'revision': 4,
        });
        final presence = page.payloads('home-presence');
        expect(presence, hasLength(1));
        final residents = presence.single['residents'] as List;
        expect((residents.single as Map)['residentId'], 'ai-1');
        expect((residents.single as Map)['x'], 1.0);
        expect((residents.single as Map)['z'], -1.0);
        expect((residents.single as Map)['role'], 'own_ai');

        // Next snapshot: same front door (rev 4) and unchanged resident, plus
        // a newly opened back door (rev 1): only the changed door goes out.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 6,
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 4},
              {'doorId': 'back', 'state': 'open', 'revision': 1},
            ],
            residents: [_homeResident('ai-1', cellId: 'living')],
          ),
        );
        await settle(tester);
        expect(page.payloads('door-state'), [
          {'doorId': 'front', 'state': 'open', 'revision': 3},
          {'doorId': 'front', 'state': 'closed', 'revision': 4},
          {'doorId': 'back', 'state': 'open', 'revision': 1},
        ]);
        expect(page.payloads('home-presence'), hasLength(1));

        // A later snapshot carrying an older front revision is ignored.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 7,
            doors: const [
              {'doorId': 'front', 'state': 'open', 'revision': 2},
              {'doorId': 'back', 'state': 'open', 'revision': 1},
            ],
            residents: [_homeResident('ai-1', cellId: 'living')],
          ),
        );
        await settle(tester);
        expect(page.payloads('door-state'), hasLength(3));

        // A slow door-interact response older than the snapshot is ignored too.
        source.doorReply = const WorldDoorState(
          doorId: 'front',
          state: 'open',
          revision: 3,
        );
        page.say('door-interact', {'doorId': 'front', 'open': true});
        await settle(tester);
        expect(page.payloads('door-state'), hasLength(3));

        // A newer authoritative door reply is forwarded.
        source.doorReply = const WorldDoorState(
          doorId: 'front',
          state: 'open',
          revision: 5,
        );
        page.say('door-interact', {'doorId': 'front', 'open': true});
        await settle(tester);
        expect(page.payloads('door-state').last, {
          'doorId': 'front',
          'state': 'open',
          'revision': 5,
        });

        // A 403 denial arrives as locked without a revision (the door object
        // did not change). It is an authoritative refusal, not a stale echo:
        // it is forwarded at the door's known revision instead of dropped.
        source.doorReply = const WorldDoorState(
          doorId: 'front',
          state: 'locked',
          reason: 'door_locked',
        );
        page.say('door-interact', {'doorId': 'front', 'open': true});
        await settle(tester);
        expect(page.payloads('door-state').last, {
          'doorId': 'front',
          'state': 'locked',
          'revision': 5,
          'reason': 'door_locked',
        });
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'indoor walk submits the current cell and applies the host player correction',
      (tester) async {
        final source = sourceWithEntry();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);

        // A reloaded page inside an online home is offered walk authority.
        page.say('hello', _hello);
        await tester.pump();
        final ack = page.sent.lastWhere((m) => m['type'] == 'hello-ack');
        expect((ack['payload'] as Map)['config'], containsPair('walk', true));

        page.say('input', {
          'seq': 9,
          'move': {'x': 0.6, 'z': -0.2},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(source.indoorIntents, [('alice', 'living', 0.6, -0.2, 9)]);
        final players = page.payloads('player');
        expect(players.last, {
          'seq': 9,
          'x': 1.25,
          'z': -0.75,
          'yaw': 0.5,
          'indoor': true,
          'cellId': 'living',
        });

        // Without an explicit cellId the screen uses the current room.
        page.say('input', {
          'seq': 10,
          'move': {'x': 0.0, 'z': 0.0},
          'indoor': true,
        });
        await settle(tester);
        expect(source.indoorIntents.last, ('alice', 'living', 0.0, 0.0, 10));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'room-change applies the host player correction before switching the room',
      (tester) async {
        final source = sourceWithEntry();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 1)]);
        expect(page.payloads('player').last, {
          'seq': 1,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'bedroom',
        });
        expect(page.types, containsAllInOrder(['player', 'home-room']));
        expect(page.payloads('home-room').single['roomId'], 'bedroom');
        expect(find.textContaining('已进入室内 · 卧室'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'room-change shares one walk watermark with page inputs and host responses',
      (tester) async {
        // The host may answer with a higher seq than the intent (max of last
        // accepted and intent): 3 -> 7 here.
        final source = sourceWithEntry()..indoorSeqBump = 4;
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('input', {
          'seq': 3,
          'move': {'x': 0.5, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(page.payloads('player').last['seq'], 7);

        // roomChange must be strictly above the host watermark (7), not the
        // page's next counter (4), or the host rejects it with 409.
        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 8)]);
        expect(page.payloads('player').last, {
          'seq': 8,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'bedroom',
        });
        expect(page.payloads('home-room').single['roomId'], 'bedroom');
        expect(find.textContaining('已进入室内 · 卧室'), findsOneWidget);

        // Later walking keeps advancing from the same watermark.
        page.say('input', {
          'seq': 9,
          'move': {'x': 0.0, 'z': 0.5},
          'indoor': true,
          'cellId': 'bedroom',
        });
        await settle(tester);
        expect(page.payloads('player').last['seq'], 13);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a rejected room-change keeps the room and sends the old-cell correction',
      (tester) async {
        final source = sourceWithEntry();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.roomChangeError = const HostRequestException(
          Failure(FailureCode.forbidden, 'door_closed'),
        );

        // Rejected before any walk correction: the correction names the old
        // room (living) so the page leaves its local door-cross prediction.
        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 1)]);
        expect(page.payloads('player').last, {
          'seq': 0,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'living',
        });
        expect(page.types, isNot(contains('home-room')));
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

        // Walk once so the host-authoritative pose is known (seq 2 applied).
        page.say('input', {
          'seq': 2,
          'move': {'x': 1.0, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(page.payloads('player').last, {
          'seq': 2,
          'x': 1.25,
          'z': -0.75,
          'yaw': 0.5,
          'indoor': true,
          'cellId': 'living',
        });

        final before = page.payloads('player').length;
        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        // Watermark 2 (input/host seq) beats the previous roomChange seq 1.
        expect(source.rooms, [
          ('alice', 'bedroom', 1),
          ('alice', 'bedroom', 3),
        ]);
        expect(page.payloads('player'), hasLength(before + 1));
        expect(page.payloads('player').last, {
          'seq': 2,
          'x': 1.25,
          'z': -0.75,
          'yaw': 0.5,
          'indoor': true,
          'cellId': 'living',
        });
        expect(page.types, isNot(contains('home-room')));
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);
        expect(find.textContaining('已进入室内 · 卧室'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a stale walk response arriving after a room switch never rewinds the player',
      (tester) async {
        final source = sourceWithEntry();
        source.indoorGate = Completer<void>();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('input', {
          'seq': 5,
          'move': {'x': 1.0, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await tester.pump();
        expect(source.indoorIntents, hasLength(1));

        // While the walk response is still in flight, the page crosses a door.
        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 6)]);
        expect(page.payloads('player').single, {
          'seq': 6,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'bedroom',
        });

        // The delayed walk response answers seq 5 < applied 6: dropped.
        source.indoorGate!.complete();
        await settle(tester);
        expect(page.payloads('player'), hasLength(1));
        expect(page.payloads('player').single['seq'], 6);
        expect(find.textContaining('已进入室内 · 卧室'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'enter-home sends doors atomically in home and opens the self cell room first',
      (tester) async {
        final source = sourceWithEntry(
          doors: const [
            WorldDoorState(
              doorId: 'front',
              state: 'open',
              revision: 3,
              pendingClose: true,
            ),
            WorldDoorState(doorId: 'back', state: 'closed'),
          ],
        );
        var selfRecord = WorldPresenceRecord(
          residentId: 'alice',
          spaceId: 'alice',
          x: 1.5,
          y: 0,
          z: -2,
          motion: 'idle',
          updatedAt: _now,
          location: 'indoor',
          cellId: 'bedroom',
        );
        source.entryPositions = [selfRecord];
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice', 'doorId': 'front'});
        await settle(tester);

        // The initial home carries the host's door objects in the same
        // envelope and is already framed on the self record's room.
        final home = page.payloads('home').single;
        expect(home['roomId'], 'bedroom');
        expect(home['doors'], [
          {
            'doorId': 'front',
            'state': 'open',
            'revision': 3,
            'pendingClose': true,
          },
          {'doorId': 'back', 'state': 'closed', 'revision': 0},
        ]);
        expect(
          page.types.indexOf('home'),
          lessThan(page.types.indexOf('door-state')),
        );
        // Individual door-state still follows for older pages and later changes.
        expect(page.payloads('door-state'), [
          {
            'doorId': 'front',
            'state': 'open',
            'revision': 3,
            'pendingClose': true,
          },
          {'doorId': 'back', 'state': 'closed', 'revision': 0},
        ]);
        expect(find.textContaining('已进入室内 · 卧室'), findsOneWidget);

        // A later door change is reflected in the atomic state a reloaded page
        // receives, and the room stays on the host-chosen one.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            doors: const [
              {'doorId': 'front', 'state': 'closed', 'revision': 4},
              {'doorId': 'back', 'state': 'closed', 'revision': 0},
            ],
          ),
        );
        await settle(tester);
        page.say('hello', _hello);
        await settle(tester);
        final reloaded = page.payloads('home').last;
        expect(reloaded['roomId'], 'bedroom');
        expect(reloaded['doors'], [
          {'doorId': 'front', 'state': 'closed', 'revision': 4},
          {'doorId': 'back', 'state': 'closed', 'revision': 0},
        ]);

        // Legacy fallback: no valid self cellId (or no self record) keeps the
        // old behaviour of opening the first room.
        await tester.tap(find.byKey(const Key('street3d-exit-home')));
        await tester.pump();
        selfRecord = WorldPresenceRecord(
          residentId: 'alice',
          spaceId: 'alice',
          x: 0,
          y: 0,
          z: 0,
          motion: 'idle',
          updatedAt: _now,
          location: 'indoor',
        );
        source.entryPositions = [selfRecord];
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(page.payloads('home').last['roomId'], 'living');
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a page reload keeps the persistent player-seq gate and drops the pre-reload response',
      (tester) async {
        final source = sourceWithEntry();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('input', {
          'seq': 5,
          'move': {'x': 0.5, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(page.payloads('player').single['seq'], 5);

        // The old page has an intent in flight when it reloads (hello).
        final oldGate = Completer<void>();
        source.indoorGate = oldGate;
        page.say('input', {
          'seq': 12,
          'move': {'x': 1.0, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await tester.pump();
        expect(source.indoorIntents, hasLength(2));

        page.say('hello', _hello);
        await settle(tester);

        // The delayed pre-reload answer (seq 12 > the 5 applied before the
        // reload) must not be forwarded to the fresh page.
        oldGate.complete();
        await settle(tester);
        expect(page.payloads('player'), hasLength(1));
        expect(page.payloads('player').single['seq'], 5);

        // The fresh page's first authoritative correction (above the
        // persistent watermark, as the page seeds it from wall-clock time) is
        // still forwarded.
        source.indoorGate = null;
        page.say('input', {
          'seq': 20,
          'move': {'x': 0.5, 'z': 0.5},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(page.payloads('player').last, {
          'seq': 20,
          'x': 1.25,
          'z': -0.75,
          'yaw': 0.5,
          'indoor': true,
          'cellId': 'living',
        });

        // Re-entry does not reset the gate either, but the new page's accepted
        // correction still gets through.
        await tester.tap(find.byKey(const Key('street3d-exit-home')));
        await tester.pump();
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        page.say('input', {
          'seq': 30,
          'move': {'x': 0.0, 'z': 1.0},
          'indoor': true,
          'cellId': 'living',
        });
        await settle(tester);
        expect(page.payloads('player').last['seq'], 30);
        final seqs = [
          for (final player in page.payloads('player')) player['seq'],
        ];
        expect(seqs, [5, 20, 30]);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a rate-limited room-change waits for the next legal slot instead of rolling back',
      (tester) async {
        final source = sourceWithEntry()..roomChangeRateLimits = 1;
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 1)]);
        // 429 is not a rejection: no rollback correction, no room switch.
        expect(page.payloads('player'), isEmpty);
        expect(page.types, isNot(contains('home-room')));
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

        // At the next legal slot the queued room change retries with a higher
        // seq and succeeds authoritatively.
        await tester.pump(const Duration(milliseconds: 250));
        await settle(tester);
        expect(source.rooms, [
          ('alice', 'bedroom', 1),
          ('alice', 'bedroom', 2),
        ]);
        expect(page.payloads('player').single, {
          'seq': 2,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'bedroom',
        });
        expect(page.payloads('home-room').single['roomId'], 'bedroom');
        expect(find.textContaining('已进入室内 · 卧室'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'repeated rate limits are bounded before the old-cell correction',
      (tester) async {
        final source = sourceWithEntry()..roomChangeRateLimits = 99;
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        page.say('room-change', {'roomId': 'bedroom'});
        await settle(tester);
        expect(source.rooms, [('alice', 'bedroom', 1)]);
        expect(page.payloads('player'), isEmpty);
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

        for (var i = 0; i < 2; i++) {
          await tester.pump(const Duration(milliseconds: 250));
          await settle(tester);
        }
        expect(source.rooms, [
          ('alice', 'bedroom', 1),
          ('alice', 'bedroom', 2),
          ('alice', 'bedroom', 3),
        ]);
        // Only after the bounded retries are exhausted is the page pulled back.
        expect(page.payloads('player').single, {
          'seq': 2,
          'x': 0,
          'z': 0,
          'indoor': true,
          'cellId': 'living',
        });
        expect(page.types, isNot(contains('home-room')));
        expect(find.textContaining('已进入室内 · 客厅'), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 1000));
        await settle(tester);
        expect(source.rooms, hasLength(3));
        expect(page.payloads('player'), hasLength(1));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a frozen interior resubscribes with afterSeq/epoch and recovers on the snapshot',
      (tester) async {
        final source = _ResubscribeSource(_street(furnished: true))
          ..entryEpoch = 'ep1'
          ..entrySeq = 4;
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);

        source.homeSync.acceptSnapshot(_homeSnapshot(seq: 5));
        await settle(tester);
        expect(source.homeSync.stateFor('alice')?.seq, 5);

        // Stream loss: HomeSync freezes locally; the screen resubscribes the
        // current home with the last seq/epoch and feeds the receipt.
        source.homeSync.onConnectionLost();
        await settle(tester);
        expect(source.resubscribeCalls, [('alice', 5, 'ep1')]);
        final recovered = source.homeSync.stateFor('alice');
        expect(recovered?.seq, 6);
        expect(recovered?.frozen, isFalse);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'reconnect resubscribe retries are bounded and leave the interior frozen on failure',
      (tester) async {
        final source = _ResubscribeSource(_street(furnished: true))
          ..entryEpoch = 'ep1'
          ..entrySeq = 4
          ..resubscribeFailures = 99;
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.homeSync.acceptSnapshot(_homeSnapshot(seq: 5));
        await settle(tester);

        source.homeSync.onConnectionLost();
        await settle(tester);
        expect(source.resubscribeCalls, hasLength(1));
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsOneWidget);
        expect(source.homeSync.stateFor('alice')?.frozen, isTrue);

        // Bounded backoff: immediate, then 1s, 2s, 4s, 8s (5 attempts total),
        // spanning the event stream's reconnect window.
        await tester.pump(const Duration(milliseconds: 500));
        await settle(tester);
        expect(source.resubscribeCalls, hasLength(1), reason: '1s backoff');
        await tester.pump(const Duration(milliseconds: 500));
        await settle(tester);
        expect(source.resubscribeCalls, hasLength(2), reason: '2nd attempt');
        for (final ticks in [4, 8, 16]) {
          for (var i = 0; i < ticks; i++) {
            await tester.pump(const Duration(milliseconds: 500));
          }
          await settle(tester);
        }
        expect(source.resubscribeCalls, hasLength(5));
        // No further attempts after the bound; the interior stays frozen.
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        await settle(tester);
        expect(source.resubscribeCalls, hasLength(5));
        expect(source.homeSync.stateFor('alice')?.frozen, isTrue);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a source without resubscribe support stays frozen after connection loss',
      (tester) async {
        // `_HomeSyncSource` has home sync but no Street3DHomeResubscribeSource.
        final source = sourceWithEntry();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        source.homeSync.acceptSnapshot(_homeSnapshot(seq: 5));
        await settle(tester);

        source.homeSync.onConnectionLost();
        await settle(tester);
        expect(source.homeSync.stateFor('alice')?.frozen, isTrue);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsOneWidget);

        await tester.pump(const Duration(seconds: 2));
        await settle(tester);
        expect(source.homeSync.stateFor('alice')?.frozen, isTrue);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'a revocation terminal frame exits home and clears the interior',
      (tester) async {
        final source = sourceWithEntry(
          doors: const [
            WorldDoorState(doorId: 'front', state: 'open', revision: 3),
          ],
        );
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        final sentBefore = page.sent.length;

        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 5, revoked: true, reason: 'access_revoked'),
        );
        await settle(tester);

        expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
        expect(find.text('3D 街区'), findsOneWidget);
        expect(find.text('室内访问权限已被撤销，已返回街区。'), findsOneWidget);
        expect(source.homeSync.stateFor('alice')?.revoked, isTrue);
        final after = page.sent.sublist(sentBefore);
        expect(after.map((m) => m['type']), contains('home-exit'));
        expect(after.map((m) => m['type']), isNot(contains('home-presence')));
        expect(after.map((m) => m['type']), isNot(contains('door-state')));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'pausing drops an in-flight indoor intent before it can correct',
      (tester) async {
        final source = sourceWithEntry();
        source.indoorGate = Completer<void>();
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        page.say('input', {
          'seq': 20,
          'move': {'x': 1.0, 'z': 0.0},
          'indoor': true,
          'cellId': 'living',
        });
        await tester.pump();
        expect(source.indoorIntents, hasLength(1));

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        source.indoorGate!.complete();
        await settle(tester);
        expect(page.payloads('player'), isEmpty);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await settle(tester);
        // Resuming never replays the dropped direction either.
        expect(source.indoorIntents, hasLength(1));
        await tester.pumpWidget(const SizedBox());
      },
    );
  });

  group('R3/W5 interactions, guest interior and cold-start recovery', () {
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 6; i++) {
        await tester.pump();
      }
    }

    _InteractSource interactSource({
      bool friend = false,
      List<WorldObjectState> objects = const [],
      int? layoutVersion,
      int? generation,
      List<WorldPresenceRecord> positions = const [],
      List<WorldDoorState> doors = const [],
    }) => _InteractSource(_street(furnished: true, includeFriend: friend))
      ..entryEpoch = 'ep1'
      ..entrySeq = 4
      ..entryDoors = doors
      ..entryPositions = positions
      ..entryObjects = objects
      ..entryLayoutVersion = layoutVersion
      ..entryGeneration = generation;

    const seat = WorldObjectState(
      objectId: 'furn:seat-1',
      kind: 'seat',
      roomId: 'living',
      revision: 1,
      state: 'available',
      x: 1.5,
      z: 2.5,
      yaw: 0.5,
    );
    const light = WorldObjectState(
      objectId: 'light:living:ceiling',
      kind: 'light',
      roomId: 'living',
      revision: 0,
      state: 'on',
    );

    Future<_Surface> enterSelf(
      WidgetTester tester,
      _InteractSource source,
    ) async {
      final page = await _Harness(source).connect(tester);
      page.say('enter-home', {'spaceId': 'alice'});
      await settle(tester);
      expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
      return page;
    }

    Map<String, Object?> interactPayload(
      _Surface page, {
      String requestId = 'req-1',
      String action = 'seat.sit',
      String objectId = 'furn:seat-1',
      int? generation,
      int? controlGen,
      String? slotId = '0',
      int? expectedObjectRevision = 1,
      int? layoutVersion = 2,
    }) {
      final home = page.payloads('home').last;
      return {
        'requestId': requestId,
        'action': action,
        'objectId': objectId,
        'slotId': ?slotId,
        'expectedObjectRevision': ?expectedObjectRevision,
        'layoutVersion': ?layoutVersion,
        'generation': ?(generation ?? home['generation'] as int?),
        'controlGen': ?(controlGen ?? home['controlGen'] as int?),
      };
    }

    testWidgets(
      'enter-home carries objects/safePoint/versions; interact forwards and echoes',
      (tester) async {
        final entryPositions = [
          WorldPresenceRecord(
            residentId: 'alice',
            spaceId: 'alice',
            x: 10.5,
            y: 0,
            z: -6.0,
            motion: 'idle',
            updatedAt: _now,
            location: 'indoor',
            cellId: 'living',
            yaw: 0.25,
          ),
        ];
        final source = interactSource(
          objects: const [seat, light],
          layoutVersion: 2,
          generation: 3,
          positions: entryPositions,
        );
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);

        final home = page.payloads('home').single;
        expect(home['layoutVersion'], 2);
        expect(home['generation'], 3);
        expect(home['epoch'], 1);
        expect(home['controlGen'], isA<int>());
        final controlGen = home['controlGen'] as int;
        expect((home['objects'] as List), hasLength(2));
        expect((home['safePoint'] as Map)['x'], 10.5);
        expect((home['safePoint'] as Map)['z'], -6.0);
        expect((home['safePoint'] as Map)['roomId'], 'living');
        expect(home.containsKey('viewerId'), isFalse);
        expect(home.containsKey('hostSpaceId'), isFalse);
        // The page gets the objects atomically in home, not via a late object-state.
        expect(page.payloads('object-state'), isEmpty);
        expect(page.payloads('interact-state'), isEmpty);

        page.say(
          'interact',
          interactPayload(
            page,
            action: 'seat.sit',
            slotId: '0',
            expectedObjectRevision: 1,
            layoutVersion: 2,
            generation: 3,
            controlGen: controlGen,
          )..['target'] = {'x': 1.5, 'z': 2.5, 'yaw': 0.5},
        );
        await settle(tester);

        expect(source.interactCalls, hasLength(1));
        final call = source.interactCalls.single;
        expect(call['spaceId'], 'alice');
        expect(call['commandId'], 'w5-1');
        expect(call['action'], 'seat.sit');
        expect(call['objectId'], 'furn:seat-1');
        expect(call['slotId'], '0');
        expect(call['expectedObjectRevision'], 1);
        expect(call['layoutVersion'], 2);
        expect(call['target'], {'x': 1.5, 'z': 2.5, 'yaw': 0.5});

        final receipt = page.payloads('interact-state').single;
        expect(receipt['requestId'], 'req-1');
        expect(receipt['commandId'], 'w5-1');
        expect(receipt['action'], 'seat.sit');
        expect(receipt['objectId'], 'furn:seat-1');
        expect(receipt['status'], 'completed');
        expect(receipt['state'], 'occupied');
        expect(receipt['objectRevision'], 2);
        expect(receipt['claimId'], 'claim-seat-1');
        expect(receipt['slotId'], '0');
        expect(receipt['landing'], {
          'roomId': 'living',
          'x': 1.0,
          'z': 2.0,
          'yaw': 0.5,
        });
        expect(receipt['layoutVersion'], 2);
        expect(receipt['generation'], 3);
        expect(receipt['controlGen'], controlGen);

        // Retrying the same page request reuses the host idempotency key.
        page.say(
          'interact',
          interactPayload(
            page,
            action: 'seat.sit',
            slotId: '0',
            expectedObjectRevision: 1,
            layoutVersion: 2,
            generation: 3,
            controlGen: controlGen,
          ),
        );
        await settle(tester);
        expect(source.interactCalls, hasLength(2));
        expect(source.interactCalls[1]['commandId'], 'w5-1');
        // A different request gets a fresh commandId.
        page.say(
          'interact',
          interactPayload(
            page,
            requestId: 'req-2',
            action: 'light.toggle',
            objectId: 'light:living:ceiling',
            slotId: null,
            expectedObjectRevision: 0,
            layoutVersion: 2,
            generation: 3,
            controlGen: controlGen,
          ),
        );
        await settle(tester);
        expect(source.interactCalls, hasLength(3));
        expect(source.interactCalls[2]['commandId'], 'w5-2');
        expect(page.payloads('interact-state'), hasLength(3));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'seat only completes on host confirmation; rejected reasons show unified copy',
      (tester) async {
        final source = interactSource(objects: const [seat], layoutVersion: 2);
        final page = await enterSelf(tester, source);

        // While the host has not answered, no seat receipt is fabricated.
        source.interactGate = Completer<void>();
        page.say('interact', interactPayload(page));
        await tester.pump();
        expect(source.interactCalls, hasLength(1));
        expect(page.payloads('interact-state'), isEmpty);
        expect(find.byKey(const Key('street3d-interact-notice')), findsNothing);
        source.interactGate!.complete();
        source.interactGate = null;
        await settle(tester);
        expect(page.payloads('interact-state').single['status'], 'completed');

        // Host rejections arrive as rejected receipts with the reason and a hint.
        final cases = <(String, String, String)>[
          ('seat_occupied', 'seat.sit', '这个座位刚有人坐下'),
          ('too_far', 'seat.sit', '离得太远'),
          ('out_of_room', 'item.place', '这里放不下'),
          ('furniture_collision', 'item.place', '这里放不下'),
          ('stale_object_revision', 'seat.sit', '状态已变化，请重试'),
          ('stale_layout', 'light.toggle', '房间布局已变化，请重试'),
          ('blocked', 'seat.sit', '已没有互动权限'),
          ('host_absent', 'light.toggle', '主人不在，稍后再试'),
          ('claim_expired', 'seat.stand', '占用已过期，请重试'),
        ];
        for (var i = 0; i < cases.length; i++) {
          final (reason, action, copy) = cases[i];
          source.interactReply = (call) => WorldInteractReceipt(
            commandId: call['commandId'] as String,
            action: action,
            objectId: call['objectId'] as String,
            completed: false,
            reason: reason,
            objectRevision: 5,
            layoutVersion: 2,
          );
          page.say(
            'interact',
            interactPayload(
              page,
              requestId: 'rej-$i',
              action: action,
              objectId: action == 'light.toggle'
                  ? 'light:living:ceiling'
                  : 'furn:seat-1',
              slotId: action.startsWith('seat.') ? '0' : null,
            ),
          );
          await settle(tester);
          final receipt = page.payloads('interact-state').last;
          expect(receipt['status'], 'rejected', reason: reason);
          expect(receipt['reason'], reason);
          expect(receipt['objectRevision'], 5);
          expect(find.text(copy), findsOneWidget, reason: reason);
        }
        // Unknown transport failures still terminate the page request honestly.
        source.interactReply = null;
        source.interactError = const HostRequestException(
          Failure(FailureCode.unavailable, 'down'),
        );
        page.say(
          'interact',
          interactPayload(page, requestId: 'net-1', action: 'seat.sit'),
        );
        await settle(tester);
        final net = page.payloads('interact-state').last;
        expect(net['status'], 'rejected');
        expect(net['reason'], 'timeout');
        expect(find.text('宿主没有回应，请重试'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'R3/U1: at 200% text the interact reason clears the home controls and is whole',
      (tester) async {
        for (final width in [360.0, 390.0]) {
          tester.view.physicalSize = Size(width, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          tester.platformDispatcher.textScaleFactorTestValue = 2;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          const reason = '连接中断，位置已冻结；30 秒内可重连';
          final source = interactSource(objects: const [seat], layoutVersion: 2)
            ..interactReply = (call) => WorldInteractReceipt(
              commandId: call['commandId'] as String,
              action: 'seat.sit',
              objectId: 'furn:seat-1',
              completed: false,
              reason: 'disconnect',
              objectRevision: 5,
              layoutVersion: 2,
            );
          final page = await enterSelf(tester, source);
          page.say('interact', interactPayload(page));
          await settle(tester);

          final noticeFinder = find.byKey(
            const Key('street3d-interact-notice'),
          );
          final controlsFinder = find.byKey(
            const Key('street3d-home-interior'),
          );
          expect(noticeFinder, findsOneWidget, reason: 'width $width');
          expect(controlsFinder, findsOneWidget, reason: 'width $width');
          expect(find.text(reason), findsOneWidget, reason: 'width $width');
          final notice = tester.getRect(noticeFinder);
          final controls = tester.getRect(controlsFinder);
          expect(
            notice.overlaps(controls),
            isFalse,
            reason: 'width $width: notice $notice vs controls $controls',
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'width $width must not overflow',
          );

          // The reason is information the user must read: never ellipsized.
          final text = tester.widget<Text>(
            find.descendant(of: noticeFinder, matching: find.byType(Text)),
          );
          expect(text.data, reason);
          expect(text.maxLines, isNull, reason: 'reason must not be capped');
          expect(text.overflow, isNot(TextOverflow.ellipsis));

          // Screen readers hear the rejection as it appears.
          final liveRegion = find.ancestor(
            of: noticeFinder,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  (widget.properties.liveRegion ?? false),
            ),
          );
          expect(liveRegion, findsOneWidget);
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'a movable seat follows host held/available states on pick, place and re-entry',
      (tester) async {
        const heldSeat = WorldObjectState(
          objectId: 'furn:seat-1',
          kind: 'seat',
          roomId: 'living',
          revision: 3,
          state: 'held',
          heldBySelf: true,
          slotId: '@carry',
          x: 1.5,
          z: 2.5,
          yaw: 0.5,
        );
        final source =
            interactSource(
                objects: const [heldSeat],
                layoutVersion: 2,
                generation: 3,
              )
              ..interactReply = (call) => WorldInteractReceipt(
                commandId: call['commandId'] as String,
                action: call['action'] as String,
                objectId: call['objectId'] as String,
                completed: true,
                // Host semantics: a carried chair is `held`, and placing it returns
                // it to `available` (not `placed`).
                state: call['action'] == 'item.pick' ? 'held' : 'available',
                objectRevision: 4,
                layoutVersion: 2,
                claimId: call['action'] == 'item.pick' ? 'claim-carry-1' : null,
                landing: call['action'] == 'item.place'
                    ? const WorldInteractLanding(
                        roomId: 'living',
                        x: 2.0,
                        z: 1.0,
                        yaw: 0.0,
                      )
                    : null,
              );
        final page = await enterSelf(tester, source);

        // (Re-)entry with a held seat is accepted and sent atomically.
        final home = page.payloads('home').single;
        final objects = home['objects'] as List;
        expect(objects, hasLength(1));
        expect((objects.single as Map)['kind'], 'seat');
        expect((objects.single as Map)['state'], 'held');
        expect((objects.single as Map)['slotId'], '@carry');

        page.say(
          'interact',
          interactPayload(
            page,
            requestId: 'pick-1',
            action: 'item.pick',
            objectId: 'furn:seat-1',
            slotId: '@carry',
            expectedObjectRevision: 3,
          ),
        );
        await settle(tester);
        final picked = page.payloads('interact-state').single;
        expect(picked['status'], 'completed');
        expect(picked['state'], 'held');
        expect(picked['claimId'], 'claim-carry-1');
        expect(picked['slotId'], '@carry');

        page.say(
          'interact',
          interactPayload(
            page,
            requestId: 'place-1',
            action: 'item.place',
            objectId: 'furn:seat-1',
            slotId: '@carry',
            expectedObjectRevision: 4,
          ),
        );
        await settle(tester);
        final placed = page.payloads('interact-state').last;
        expect(placed['status'], 'completed');
        expect(placed['state'], 'available');
        expect(placed['claimId'], isNull);

        // Leaving and re-entering with the seat back to available restores it.
        await tester.tap(find.byKey(const Key('street3d-exit-home')));
        await tester.pump();
        source.entryObjects = const [
          WorldObjectState(
            objectId: 'furn:seat-1',
            kind: 'seat',
            roomId: 'living',
            revision: 5,
            state: 'available',
            slotId: '0',
          ),
        ];
        page.say('enter-home', {'spaceId': 'alice'});
        await settle(tester);
        final reentered = page.payloads('home').last;
        expect(
          ((reentered['objects'] as List).single as Map)['state'],
          'available',
        );
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'object-state follows host snapshots by generation/revision and dedupes',
      (tester) async {
        final source = interactSource(
          objects: const [seat, light],
          layoutVersion: 2,
          generation: 3,
        );
        final page = await enterSelf(tester, source);

        Map<String, Object?> snapshot(
          int seq, {
          required List<Map<String, Object?>> objects,
          int generation = 3,
        }) => _homeSnapshot(
          seq: seq,
          objects: objects,
          generation: generation,
          residents: [_homeResident('alice')],
        );
        final updated = [
          {
            'objectId': 'furn:seat-1',
            'kind': 'seat',
            'roomId': 'living',
            'revision': 2,
            'state': 'occupied',
            'occupiedBySelf': true,
          },
          {
            'objectId': 'light:living:ceiling',
            'kind': 'light',
            'roomId': 'living',
            'revision': 1,
            'state': 'off',
          },
        ];
        source.homeSync.acceptSnapshot(snapshot(5, objects: updated));
        await settle(tester);
        final first = page.payloads('object-state');
        expect(first, hasLength(1));
        expect(first.single['generation'], 3);
        expect(first.single['layoutVersion'], 2);
        final objectsOut = first.single['objects'] as List;
        expect(objectsOut, hasLength(2));
        expect((objectsOut[0] as Map)['occupiedBySelf'], true);
        expect((objectsOut[1] as Map)['state'], 'off');

        // Identical objects in a newer seq: no duplicate object-state message.
        source.homeSync.acceptSnapshot(snapshot(6, objects: updated));
        await settle(tester);
        expect(page.payloads('object-state'), hasLength(1));

        // Revision change → a new full snapshot.
        final revised = [
          {
            'objectId': 'furn:seat-1',
            'kind': 'seat',
            'roomId': 'living',
            'revision': 3,
            'state': 'available',
          },
          updated[1],
        ];
        source.homeSync.acceptSnapshot(snapshot(7, objects: revised));
        await settle(tester);
        expect(page.payloads('object-state'), hasLength(2));
        expect(
          ((page.payloads('object-state').last['objects'] as List).first
              as Map)['revision'],
          3,
        );

        // Recovery generation bump → full snapshot under the new generation.
        source.homeSync.acceptSnapshot(
          snapshot(8, objects: revised, generation: 4),
        );
        await settle(tester);
        expect(page.payloads('object-state'), hasLength(3));
        expect(page.payloads('object-state').last['generation'], 4);

        // A revoked frame clears the interior; no object-state for it.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(seq: 9, revoked: true, reason: 'blocked'),
        );
        await settle(tester);
        expect(page.payloads('object-state'), hasLength(3));
        expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('stale controlGen/generation and late receipts are dropped', (
      tester,
    ) async {
      final source = interactSource(
        objects: const [seat],
        layoutVersion: 2,
        generation: 3,
      );
      final page = await enterSelf(tester, source);
      final home = page.payloads('home').last;
      final controlGen = home['controlGen'] as int;

      // Old control generation (before the last home) is ignored outright.
      page.say('interact', interactPayload(page, controlGen: controlGen - 1));
      await settle(tester);
      expect(source.interactCalls, isEmpty);
      expect(page.payloads('interact-state'), isEmpty);

      // Older object generation → rejected as stale, no host call.
      page.say(
        'interact',
        interactPayload(page, requestId: 'old-gen', generation: 2),
      );
      await settle(tester);
      expect(source.interactCalls, isEmpty);
      final stale = page.payloads('interact-state').single;
      expect(stale['status'], 'rejected');
      expect(stale['reason'], 'stale_object_revision');
      expect(find.text('状态已变化，请重试'), findsOneWidget);

      // A receipt arriving after a page reload/home resend is dropped.
      source.interactGate = Completer<void>();
      page.say('interact', interactPayload(page, requestId: 'req-late'));
      await tester.pump();
      expect(source.interactCalls, hasLength(1));
      // Page reload: hello increments controlGen and re-sends home.
      page.say('hello', _hello);
      await settle(tester);
      source.interactGate!.complete();
      source.interactGate = null;
      await settle(tester);
      expect(
        page
            .payloads('interact-state')
            .where((p) => p['requestId'] == 'req-late'),
        isEmpty,
      );
      expect(page.payloads('interact-state'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'active claims renew every 2s; disconnect clears predictions and freezes; unfreeze resends home',
      (tester) async {
        final source = interactSource(
          objects: const [seat],
          layoutVersion: 2,
          generation: 3,
        );
        final page = await enterSelf(tester, source);
        // Discovery heartbeat on enter (claimIds = null).
        expect(source.heartbeatCalls, [null]);

        page.say(
          'interact',
          interactPayload(page, requestId: 'sit-1', action: 'seat.sit'),
        );
        await settle(tester);
        expect(
          page.payloads('interact-state').single['claimId'],
          'claim-seat-1',
        );

        // 2s → claim is renewed with its id.
        await tester.pump(const Duration(seconds: 2));
        await settle(tester);
        expect(source.heartbeatCalls.last, ['claim-seat-1']);

        // A live snapshot arrives; then connection loss freezes the home:
        // page is paused and claims are dropped.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            objects: const [
              {
                'objectId': 'furn:seat-1',
                'kind': 'seat',
                'roomId': 'living',
                'revision': 2,
                'state': 'occupied',
                'occupiedBySelf': true,
              },
            ],
            generation: 3,
          ),
        );
        await settle(tester);
        source.homeSync.onConnectionLost();
        await settle(tester);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsOneWidget);
        expect(page.payloads('pause'), isNotEmpty);
        final afterFreeze = source.heartbeatCalls.length;
        await tester.pump(const Duration(seconds: 2));
        await settle(tester);
        expect(source.heartbeatCalls.length, afterFreeze);

        // Recovery snapshot: page resumes, home is re-sent atomically, and the
        // claim set is rediscovered (seats never resume without a new claim).
        final homesBefore = page.payloads('home').length;
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 6,
            objects: const [
              {
                'objectId': 'furn:seat-1',
                'kind': 'seat',
                'roomId': 'living',
                'revision': 2,
                'state': 'available',
              },
            ],
            generation: 3,
          ),
        );
        await settle(tester);
        expect(find.text('宿主连接已断开，室内画面已冻结；恢复后继续同步。'), findsNothing);
        expect(page.payloads('resume'), isNotEmpty);
        expect(page.payloads('home').length, greaterThan(homesBefore));
        expect(page.payloads('home').last['objects'], hasLength(1));
        expect(source.heartbeatCalls.last, isNull);

        // A fresh seat request after recovery creates a new claim; an expired
        // heartbeat then clears local claims with a hint.
        page.say(
          'interact',
          interactPayload(page, requestId: 'sit-2', action: 'seat.sit'),
        );
        await settle(tester);
        expect(page.payloads('interact-state').last['status'], 'completed');
        source.heartbeatReply = const WorldInteractHeartbeat(
          claims: <WorldInteractClaim>[],
          layoutVersion: 2,
          expired: true,
        );
        await tester.pump(const Duration(seconds: 2));
        await settle(tester);
        expect(find.text('占用已过期，请重试'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'guest interior: real enterHome, authorized guest home, host title and blocked exit',
      (tester) async {
        final source =
            interactSource(
                friend: true,
                objects: const [seat],
                layoutVersion: 1,
                generation: 2,
              )
              ..guestLayout = _bobLayout()
              ..guestPositions = [
                WorldPresenceRecord(
                  residentId: 'bob',
                  spaceId: 'bob',
                  x: 2,
                  y: 0,
                  z: 1,
                  motion: 'idle',
                  updatedAt: _now,
                  location: 'indoor',
                  cellId: 'living',
                ),
                WorldPresenceRecord(
                  residentId: 'alice',
                  spaceId: 'bob',
                  x: 3,
                  y: 0,
                  z: 2,
                  motion: 'idle',
                  updatedAt: _now,
                  location: 'indoor',
                  cellId: 'living',
                ),
              ];
        final page = await _Harness(source).connect(tester);
        page.say('enter-home', {'spaceId': 'bob'});
        await settle(tester);

        expect(source.enters, [('bob', 'front')]);
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        final home = page.payloads('home').single;
        expect(home['viewerId'], 'alice');
        expect(home['hostSpaceId'], 'bob');
        expect(home['allowedInteractions'], ['door', 'light', 'seat']);
        expect(home['allowedInteractions'], isNot(contains('item')));
        expect(home['layoutVersion'], 1);
        expect(home['generation'], 2);
        expect((home['space'] as Map)['relation'], 'friend');
        expect((home['space'] as Map)['spaceId'], 'bob');
        // Residents stay in the host space and lose the unauthorized "other" role.
        final residentIds = [
          for (final r in home['residents'] as List) (r as Map)['residentId'],
        ];
        expect(residentIds, ['bob', 'alice']);

        expect(find.text('阿青的家'), findsOneWidget);
        expect(find.text('在 阿青 的家 · 客厅'), findsOneWidget);
        expect(find.byKey(const Key('street3d-visitor-hint')), findsOneWidget);
        expect(find.textContaining('受邀进入 阿青 的家'), findsOneWidget);

        // Guest actions forward against the host's space.
        page.say(
          'interact',
          interactPayload(
            page,
            action: 'seat.sit',
            layoutVersion: 1,
            generation: 2,
          ),
        );
        await settle(tester);
        expect(source.interactCalls.single['spaceId'], 'bob');
        expect(page.payloads('interact-state').single['status'], 'completed');

        // Blocking revokes the guest interior immediately and clears state.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            spaceId: 'bob',
            revoked: true,
            reason: 'blocked',
          ),
        );
        await settle(tester);
        expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
        expect(find.text('3D 街区'), findsOneWidget);
        expect(find.text('已被主人拉黑，已离开好友的家。'), findsOneWidget);
        final after = page.sent.map((m) => m['type']).toList();
        expect(after, contains('home-exit'));
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('guest enter-home denial with reason shows the unified copy', (
      tester,
    ) async {
      final source = interactSource(friend: true)
        ..guestLayout = _bobLayout()
        ..enterError = const HostRequestException(
          Failure(
            FailureCode.forbidden,
            'host_absent',
            details: {'reason': 'host_absent'},
          ),
        );
      final page = await _Harness(source).connect(tester);
      page.say('enter-home', {'spaceId': 'bob'});
      await settle(tester);
      expect(source.enters, [('bob', 'front')]);
      expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
      expect(find.text('主人不在，稍后再试'), findsOneWidget);
      expect(page.payloads('home'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'cold start: queries currentJourney even when local journey is empty and restores the indoor visit',
      (tester) async {
        final source =
            interactSource(
                friend: true,
                objects: const [seat],
                layoutVersion: 1,
                generation: 3,
              )
              ..guestLayout = _bobLayout()
              ..guestPositions = [
                WorldPresenceRecord(
                  residentId: 'bob',
                  spaceId: 'bob',
                  x: 2,
                  y: 0,
                  z: 1,
                  motion: 'idle',
                  updatedAt: _now,
                  location: 'indoor',
                  cellId: 'living',
                ),
              ]
              ..journeyValue = WorldJourney(
                journeyId: 'j1',
                residentId: 'alice',
                hostOwnerId: 'bob',
                location: 'indoor',
                status: 'arrived',
                updatedAt: _now,
                visitId: 'visit-1',
              )
              ..recoveryValue = _recovery(
                spaceId: 'bob',
                generation: 3,
                layoutVersion: 1,
                selfSpace: 'bob',
                x: 10.5,
                z: -6.0,
                cellId: 'living',
              );
        final page = await _Harness(source).connect(tester);
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 600));
        await settle(tester);

        expect(source.recoveryCalls, ['bob']);
        expect(source.enters, contains(('bob', 'front')));
        expect(find.byKey(const Key('street3d-home-interior')), findsOneWidget);
        expect(find.text('阿青的家'), findsOneWidget);
        final home = page.payloads('home').last;
        // Lands on the host recovery safe point, not a client-invented position.
        expect((home['safePoint'] as Map)['x'], 10.5);
        expect((home['safePoint'] as Map)['z'], -6.0);
        expect(home['generation'], 3);
        expect(home['viewerId'], 'alice');
        expect(home['hostSpaceId'], 'bob');
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('cold start: a visit ended by host restart is not re-entered', (
      tester,
    ) async {
      final source = interactSource(friend: true)
        ..guestLayout = _bobLayout()
        ..journeyValue = WorldJourney(
          journeyId: 'j1',
          residentId: 'alice',
          hostOwnerId: 'bob',
          location: 'indoor',
          status: 'arrived',
          updatedAt: _now,
          visitId: 'visit-1',
        )
        ..recoveryValue = _recovery(
          spaceId: 'bob',
          generation: 4,
          endedVisitIds: const ['visit-1'],
          selfSpace: 'alice',
          location: 'yard',
        );
      final page = await _Harness(source).connect(tester);
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 600));
      await settle(tester);

      expect(source.recoveryCalls, ['bob']);
      expect(source.enters, isEmpty);
      expect(page.payloads('home'), isEmpty);
      expect(find.text('宿主已重启，已回到安全点'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'cold start: losing access exits with the reason instead of inventing an interior',
      (tester) async {
        final source = interactSource(friend: true)
          ..guestLayout = _bobLayout()
          ..journeyValue = WorldJourney(
            journeyId: 'j1',
            residentId: 'alice',
            hostOwnerId: 'bob',
            location: 'indoor',
            status: 'arrived',
            updatedAt: _now,
            visitId: 'visit-1',
          )
          ..recoveryValue = _recovery(
            spaceId: 'bob',
            generation: 3,
            selfSpace: 'bob',
            x: 10.5,
            z: -6.0,
          )
          ..enterError = const HostRequestException(
            Failure(
              FailureCode.forbidden,
              'denied',
              details: {'reason': 'blocked'},
            ),
          );
        final page = await _Harness(source).connect(tester);
        await settle(tester);
        await tester.pump(const Duration(milliseconds: 600));
        await settle(tester);

        expect(source.enters, contains(('bob', 'front')));
        expect(page.payloads('home'), isEmpty);
        expect(find.byKey(const Key('street3d-home-interior')), findsNothing);
        expect(find.text('3D 街区'), findsOneWidget);
        expect(find.text('已没有互动权限'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'door locked is authoritative: home/doors carry it and denial keeps the known revision',
      (tester) async {
        final source = interactSource(
          doors: const [
            WorldDoorState(doorId: 'front', state: 'locked', revision: 5),
          ],
        );
        final page = await enterSelf(tester, source);
        expect(page.payloads('home').single['doors'], [
          {'doorId': 'front', 'state': 'locked', 'revision': 5},
        ]);
        expect(page.payloads('door-state'), [
          {'doorId': 'front', 'state': 'locked', 'revision': 5},
        ]);

        // Opening a locked door is denied with a locked doorState (no revision):
        // the known authoritative revision is kept and the reason is forwarded.
        source.doorReply = const WorldDoorState(
          doorId: 'front',
          state: 'locked',
          revision: 0,
          reason: 'door_locked',
        );
        page.say('door-interact', {'doorId': 'front', 'open': true});
        await settle(tester);
        expect(source.doors, [('alice', 'front', true)]);
        expect(page.payloads('door-state').last, {
          'doorId': 'front',
          'state': 'locked',
          'revision': 5,
          'reason': 'door_locked',
        });

        // The owner locking/unlocking is a real authoritative change with revision.
        source.homeSync.acceptSnapshot(
          _homeSnapshot(
            seq: 5,
            doors: const [
              {'doorId': 'front', 'state': 'locked', 'revision': 6},
            ],
          ),
        );
        await settle(tester);
        expect(page.payloads('door-state').last, {
          'doorId': 'front',
          'state': 'locked',
          'revision': 6,
        });
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'offline cached home is read-only: interactions stay off and hints never fake occupancy',
      (tester) async {
        final repository = OfflineHomeRepository(
          storage: _EmptyHomePersistence(),
          selfId: 'alice',
          ownAis: const [],
        );
        final source = _Source(_street(offline: true, furnished: true));
        final page = await _Harness(
          source,
          homeRepository: repository,
        ).connect(tester);
        final config = (page.payloads('hello-ack').single['config'] as Map);
        expect(config['interactions'], false);

        page.say('tap', {'kind': 'villa', 'id': 'alice'});
        await settle(tester);
        expect(find.text('我的家（离线）'), findsOneWidget);
        expect(find.textContaining('离线只读：物件互动已停用'), findsOneWidget);
        final home = page.payloads('home').single;
        expect(home.containsKey('objects'), isFalse);
        expect(home.containsKey('allowedInteractions'), isFalse);

        page.say('interact', {
          'requestId': 'req-1',
          'action': 'light.toggle',
          'objectId': 'light:living:ceiling',
        });
        await settle(tester);
        expect(page.payloads('interact-state'), isEmpty);
        expect(page.payloads('object-state'), isEmpty);
        expect(find.text('离线只读：物件互动已停用'), findsWidgets);
        await tester.pumpWidget(const SizedBox());
      },
    );
  });
}
