/// R3/W2 入室与室内帧契约：enterHome / subscribeHome、初始快照 + 2–5Hz 帧、
/// 先订阅后快照重放、访客 ≤4 / 同屏 ≤8、主人与访客视图一致、跨房与冻结标记。
///
/// 直接驱动 `WorldModule` 路由与 `WorldSyncService` tick（不经过 dart:io），
/// 用捕获 `WorldFrameSink` 校验实际下发的 `world.snapshot` 帧。
library;

import 'dart:async';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/http_server.dart';
import 'package:jingyu_host/src/social/friendship_routes.dart';
import 'package:jingyu_host/src/social/friendship_service.dart';

import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/world/avatars.dart';
import 'package:jingyu_host/src/world/database_visit_access_policy.dart';
import 'package:jingyu_host/src/world/sqlite_avatar_registry.dart';
import 'package:jingyu_host/src/world/sqlite_vrm_asset_store.dart';
import 'package:jingyu_host/src/world/vrm_assets.dart';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/home_sync.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

/// 主人账号与家空间同名（与生产口径一致：spaceId = 主人账号 id）。
const String _home = 'owner_b';

abstract class _IdentityStub {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Session extends _IdentityStub implements AccountSession {}

class _TestAccounts extends _IdentityStub implements AccountsDomain {
  @override
  Future<Principal?> authenticate(String bearer) async => switch (bearer) {
    'guest1' => _guest,
    'owner_b' => _owner,
    _ => null,
  };
  @override
  Future<Result<AccountSession>> scope(String bearer) async => Ok(_Session());
}

class _CaptureSink implements WorldFrameSink {
  final List<({String accountId, String deviceId, int order, Frame frame})>
  delivered = <({String accountId, String deviceId, int order, Frame frame})>[];
  int _order = 0;
  Socket? viewer;

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isErr) return;
    if (accountId == 'guest1' &&
        decoded.value is WorldSnapshotFrame &&
        (decoded.value as WorldSnapshotFrame).home) {
      viewer?.writeln(encoded);
    }
    delivered.add((
      accountId: accountId,
      deviceId: deviceId,
      order: ++_order,
      frame: decoded.value,
    ));
  }

  List<WorldSnapshotFrame> snapshots(
    String accountId,
    String spaceId, {
    bool? home,
  }) => [
    for (final d in delivered)
      if (d.accountId == accountId &&
          d.frame is WorldSnapshotFrame &&
          (d.frame as WorldSnapshotFrame).spaceId == spaceId &&
          (home == null || (d.frame as WorldSnapshotFrame).home == home))
        d.frame as WorldSnapshotFrame,
  ];

  List<WorldEventFrame> events({String? spaceId}) => [
    for (final d in delivered)
      if (d.frame is WorldEventFrame &&
          (spaceId == null || (d.frame as WorldEventFrame).spaceId == spaceId))
        d.frame as WorldEventFrame,
  ];
}

class _Fixture {
  _Fixture(
    this.clock,
    this.policy,
    this.layouts,
    this.presence,
    this.module,
    this.sync,
    this.walks,
    this.sink,
  );

  final FakeClock clock;
  final FakeVisitAccessPolicy policy;
  final InMemorySpaceLayoutStore layouts;
  final InMemoryPresenceService presence;
  final WorldModule module;
  final WorldSyncService sync;
  final WalkAuthorityService walks;
  final _CaptureSink sink;
  final Router router = Router();

  static Future<_Fixture> create() async {
    final clock = FakeClock(DateTime.utc(2026, 12, 17, 12));
    final policy = FakeVisitAccessPolicy();
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final module = WorldModule(
      layouts: layouts,
      presence: presence,
      clock: clock,
    );
    final services = HostServices();
    await module.configure(services);
    final sync = services.get<WorldSyncService>();
    final walks = services.get<WalkAuthorityService>();
    final sink = _CaptureSink();
    sync.attachSink(sink);
    final fixture = _Fixture(
      clock,
      policy,
      layouts,
      presence,
      module,
      sync,
      walks,
      sink,
    );
    module.mount(fixture.router);
    return fixture;
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Principal? principal,
    Object? body,
  }) async {
    final match = router.match(method, path);
    if (match == null) throw StateError('no route $method $path');
    return match.handler(
      HostRequest(
        method: method,
        path: path,
        principal: principal,
        body: body,
        pathParams: match.pathParams,
      ),
    );
  }

  String enterPath(String spaceId) =>
      Routes.worldSpaceEnter.replaceFirst('{spaceId}', spaceId);
  String subscribePath(String spaceId) =>
      Routes.worldSpaceHomeSubscribe.replaceFirst('{spaceId}', spaceId);
  String walkPath(String spaceId) =>
      Routes.worldPresenceSelf.replaceFirst('{spaceId}', spaceId);

  /// 保存 canonical manifest 布局（12 区），让室内行走/换房按清单 bounds 工作。
  Future<void> saveHomeLayout(String spaceId) async {
    final manifest = InteriorManifest.canonical;
    final saved = await layouts.save(
      spaceId: spaceId,
      expectedVersion: 0,
      style: RoomStyle.modern,
      rooms: [
        for (final id in manifest.roomIds)
          RoomLayout(roomId: id, name: id, furniture: const []),
      ],
      format: SpaceLayoutFormat.manifest,
      manifestVersion: manifest.version,
      manifestSha256: manifest.sha256Hex,
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
  }

  Future<void> claimHome(String ownerId, String spaceId) async {
    final registered = await presence.registerResident(
      residentId: ownerId,
      homeSpaceId: spaceId,
    );
    expect(registered.isOk, isTrue);
    await saveHomeLayout(spaceId);
  }

  Future<void> registerGuest(String guestId) async {
    final registered = await presence.registerResident(
      residentId: guestId,
      homeSpaceId: 'villa_$guestId',
    );
    expect(registered.isOk, isTrue);
  }

  /// 好友 + 指定区域的拜访；indoor 先发邀请。同一访客先结束旧拜访避免叠加。
  Future<VisitSession> visit(
    String guestId,
    VisitLocation location, {
    String hostOwnerId = _home,
  }) async {
    policy.befriend(guestId, hostOwnerId);
    for (final old in await presence.activeVisits(hostOwnerId)) {
      if (old.visitorId == guestId) {
        await presence.endVisit(old.visitId);
      }
    }
    final token = location == VisitLocation.indoor
        ? (await presence.grantInvitation(
            hostOwnerId: hostOwnerId,
            visitorId: guestId,
          )).value
        : null;
    final result = await presence.requestVisit(
      visitorId: guestId,
      hostOwnerId: hostOwnerId,
      location: location,
      invitationToken: token,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<HostResponse> enterAs(String guestId, String spaceId) => call(
    'POST',
    enterPath(spaceId),
    principal: Principal(accountId: guestId, deviceId: '$guestId-phone'),
    body: {},
  );
}

const _owner = Principal(accountId: 'owner_b', deviceId: 'owner-phone');
const _guest = Principal(accountId: 'guest1', deviceId: 'guest1-phone');
const _stranger = Principal(accountId: 'stranger', deviceId: 'stranger-phone');

/// 视图无关字段（主人与有效室内访客应逐字段一致）。
Map<String, Object?> _scene(WorldSnapshotFrame frame) => {
  'residents': [
    for (final r in frame.residents)
      {
        'residentId': r['residentId'],
        'spaceId': r['spaceId'],
        'position': r['position'],
        'motion': r['motion'],
        'location': r['location'],
        'cellId': r['cellId'],
        'yaw': r['yaw'],
        'updatedAt': r['updatedAt'],
      },
  ],
  'doors': frame.doors,
  'seq': frame.seq,
  'epoch': frame.epoch,
  'tServer': frame.tServer,
  'home': frame.home,
  'frozen': frame.frozen,
  'frozenSince': frame.frozenSince,
};

void main() {
  group('selectHomeResidents 视图无关投影', () {
    PresenceRecord rec(
      String id, {
      required String space,
      VisitLocation? location,
      required DateTime at,
    }) => PresenceRecord(
      residentId: id,
      spaceId: space,
      position: const Position(0, 0, 0),
      motion: PresenceMotion.idle,
      updatedAt: at,
      location: location,
    );

    test('排序：本家居民 → 室内居民 → 其他；同级 updatedAt 新者优先，再按 id', () {
      final t0 = DateTime.utc(2026, 12, 17, 12);
      final list = [
        rec(
          'b',
          space: 'villa',
          location: VisitLocation.indoor,
          at: t0.add(const Duration(seconds: 1)),
        ),
        rec(
          'a',
          space: 'villa',
          location: VisitLocation.indoor,
          at: t0.add(const Duration(seconds: 1)),
        ),
        rec(
          'yard',
          space: 'villa',
          location: VisitLocation.yard,
          at: t0.add(const Duration(seconds: 9)),
        ),
        rec('villa', space: 'villa', location: VisitLocation.indoor, at: t0),
        rec(
          'c',
          space: 'villa',
          location: VisitLocation.indoor,
          at: t0.add(const Duration(seconds: 2)),
        ),
      ];
      final ordered = selectHomeResidents(list, spaceId: 'villa');
      expect(ordered.map((r) => r.residentId), [
        'villa',
        'c',
        'a',
        'b',
        'yard',
      ]);
    });

    test('同屏上限 8：输入顺序不影响，溢出截断', () {
      final t0 = DateTime.utc(2026, 12, 17, 12);
      final list = [
        for (var i = 0; i < 12; i++)
          rec(
            'r$i',
            space: 'villa',
            location: VisitLocation.indoor,
            at: t0.add(Duration(seconds: i)),
          ),
      ];
      final a = selectHomeResidents(list, spaceId: 'villa');
      final b = selectHomeResidents(list.reversed.toList(), spaceId: 'villa');
      expect(a, hasLength(maxHomeResidents));
      expect(maxHomeResidents, 8);
      expect(a.map((r) => r.residentId), b.map((r) => r.residentId));
      expect(a.map((r) => r.residentId), [
        'r11',
        'r10',
        'r9',
        'r8',
        'r7',
        'r6',
        'r5',
        'r4',
      ]);
    });
  });

  group('enterHome / subscribeHome：先订阅后快照重放', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
    });

    test('enterHome 登记订阅并先下发全量室内帧，回执字段与帧一致', () async {
      final entered = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _owner,
        body: {},
      );
      expect(entered.status, 200);
      final json = entered.json! as Map<String, Object?>;
      expect(json['layout'], isA<Map<String, Object?>>());
      expect(json['positions'], isA<List<Object?>>());
      expect(json['doors'], isA<List<Object?>>());
      expect(json['epoch'], f.sync.epoch);
      expect(json['seq'], isA<int>());
      expect(json['tServer'], isA<int>());
      expect(json['frozen'], isFalse);
      expect(json.containsKey('frozenSince'), isFalse);
      expect(f.sync.homeSubscriberCount, 1);

      final frames = f.sink.snapshots('owner_b', _home, home: true);
      expect(frames, hasLength(1));
      final frame = frames.single;
      expect(frame.home, isTrue);
      expect(frame.full, isTrue);
      expect(frame.seq, json['seq']);
      expect(frame.epoch, json['epoch']);
      expect(frame.tServer, json['tServer']);
      expect(frame.frozen, isFalse);
      expect(frame.residents.map((r) => r['residentId']), ['owner_b']);
      expect(frame.doors, isA<List<Map<String, Object?>>>());

      // 再次 tick：状态未变不重复发帧（2–5Hz 仅在脏时出帧）。
      await f.sync.tick();
      expect(f.sink.snapshots('owner_b', _home, home: true), hasLength(1));
    });

    test('subscribeHome 后补一帧全量快照；游标超前/epoch 不符 reset=true', () async {
      await f.call('POST', f.enterPath(_home), principal: _owner, body: {});
      final first = f.sink.snapshots('owner_b', _home, home: true).single;

      // 同 epoch、游标等于最新帧 seq：正常续传（无缺失事件）。
      final resumed = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _owner,
        body: {'afterSeq': first.seq, 'epoch': f.sync.epoch},
      );
      expect(resumed.status, 200);
      final resumedJson = resumed.json! as Map<String, Object?>;
      expect(resumedJson['reset'], isFalse);
      expect(resumedJson['replayed'], 0);
      expect(resumedJson['gap'], isFalse);
      expect(resumedJson['full'], isTrue);
      final frames = f.sink.snapshots('owner_b', _home, home: true);
      expect(frames, hasLength(2));
      expect(frames.last.seq, resumedJson['seq']);
      expect(frames.last.seq, greaterThan(first.seq));

      // epoch 不符（宿主重启）：reset=true，仍先重放新 epoch 下的全量快照。
      final stale = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _owner,
        body: {'afterSeq': first.seq, 'epoch': 'old-epoch'},
      );
      expect(stale.status, 200);
      expect((stale.json! as Map<String, Object?>)['reset'], isTrue);

      // 游标超前于当前 seq：reset=true。
      final ahead = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _owner,
        body: {'afterSeq': 999999},
      );
      expect(ahead.status, 200);
      expect((ahead.json! as Map<String, Object?>)['reset'], isTrue);
    });

    test('subscribeHome 权限：陌生人/仅小院访客 403；有效室内访客 200 且收到初始快照', () async {
      await f.registerGuest('guest1');
      await f.visit('guest1', VisitLocation.yard);
      final yard = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _guest,
        body: {},
      );
      expect(yard.status, 403);
      expect(f.sync.homeSubscriberCount, 0);
      expect(f.sink.snapshots('guest1', _home, home: true), isEmpty);

      final stranger = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _stranger,
        body: {},
      );
      expect(stranger.status, 403);

      // 主人发邀请后该访客成为有效室内访客。
      await f.visit('guest1', VisitLocation.indoor);
      final indoor = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _guest,
        body: {},
      );
      expect(indoor.status, 200);
      final frames = f.sink.snapshots('guest1', _home, home: true);
      expect(frames, hasLength(1));
      expect(frames.single.home, isTrue);
      expect(frames.single.full, isTrue);
      expect(
        frames.single.residents.map((r) => r['residentId']),
        containsAll(['owner_b', 'guest1']),
      );
    });
  });

  group('2–5Hz 室内帧、跨房与主人/访客视图一致', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      // 主人进入自己家（登记室内订阅 + 初始快照）。
      final entered = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _owner,
        body: {},
      );
      expect(entered.status, 200);
    });

    test(
      'SQLite viewers receive isolated indoor grants across resubscription',
      () async {
        final root = await Directory.systemTemp.createTemp('w7-room-');
        final db = await SqliteDatabase.open(
          '${root.path}/db.sqlite',
          migrations: defaultMigrationPlan(),
        );
        addTearDown(() async {
          await db.close();
          await root.delete(recursive: true);
        });
        Future<void> seedAccount(String id, {String kind = 'human'}) async {
          await db.execute(
            'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
            'password_hash, failed_passwords, locked_until) '
            'VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
            [id, id, kind, kind == 'human' ? 'hash' : null],
          );
        }

        Future<void> seedFriendship(String a, String b) async {
          final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
          await db.execute(
            'INSERT INTO friendships(account_low, account_high, created_at) '
            'VALUES (?, ?, 1)',
            pair,
          );
        }

        for (final id in [_home, 'guest1', 'guest2']) {
          await seedAccount(id);
        }
        await seedFriendship(_home, 'guest1');
        final store = SqliteVrmAssetStore(
          database: db,
          rootDirectory: Directory.fromUri(root.uri.resolve('vrm')),
          clock: f.clock,
        );
        final service = VrmAssetService(
          store: store,
          policy: DatabaseVisitAccessPolicy(database: db),
          clock: f.clock,
        );
        final registry = SqliteAvatarRegistry(database: db, clock: f.clock);
        final live = Platform.environment['W7_LIVE'] == '1';
        final data = live
            ? List.filled(VrmAssetLimits.chunkBytes + 1, 7)
            : [1, 2, 3];
        final digest = sha256.convert(data).toString();
        Future<void> upload(String assetId, List<int> bytes) async {
          final bytesDigest = sha256.convert(bytes).toString();
          await service.create(ownerId: _home, assetId: assetId);
          await service.uploadChunk(
            ownerId: _home,
            assetId: assetId,
            index: 0,
            bytes: live ? bytes.sublist(0, VrmAssetLimits.chunkBytes) : bytes,
          );
          if (live) {
            await service.uploadChunk(
              ownerId: _home,
              assetId: assetId,
              index: 1,
              bytes: bytes.sublist(VrmAssetLimits.chunkBytes),
            );
          }
          expect(
            (await service.complete(
              ownerId: _home,
              assetId: assetId,
              sha256: bytesDigest,
              sizeBytes: bytes.length,
            )).isOk,
            isTrue,
          );
        }

        await upload('asset', data);
        final profile = (await registry.register(
          ownerId: _home,
          deviceId: 'owner-phone',
          kind: AvatarKind.vrm,
          modelId: digest,
        )).value;
        expect(
          (await registry.enable(
            ownerId: _home,
            deviceId: 'owner-phone',
            avatarId: profile.avatarId,
            expectedRevision: 1,
          )).isOk,
          isTrue,
        );
        f.sync.roomModel = (viewer, resident) =>
            registry.roomModel(service, viewer, resident);
        await f.registerGuest('guest2');
        const other = Principal(accountId: 'guest2', deviceId: 'guest2-phone');
        for (final guest in [_guest, other]) {
          await f.visit(guest.accountId, VisitLocation.indoor);
          expect(
            (await f.call(
              'POST',
              f.enterPath(_home),
              principal: guest,
              body: {},
            )).status,
            200,
          );
        }
        Object? model(String viewer) => f.sink
            .snapshots(viewer, _home, home: true)
            .last
            .residents
            .firstWhere((r) => r['residentId'] == _home)['publicVrm'];
        var authGeneration = 1;
        var operation = 0;
        final captures = <Map<String, dynamic>>[];
        void capture(String label, {String version = 'v1'}) {
          final frame = f.sink.snapshots('guest1', _home, home: true).last;
          final wire = jsonDecode(encodeFrame(frame)) as Map<String, dynamic>;
          wire['w7Trace'] = {
            'owner': _home,
            'version': version,
            'authGeneration': authGeneration,
            'op': ++operation,
            'label': label,
          };
          captures.add(wire);
          print('W7 trace ${jsonEncode(wire['w7Trace'])}');
        }

        await f.sync.tick();
        expect(model('guest1'), containsPair('sha256', digest));
        expect(model('guest2'), isNull);
        capture('v1-shared', version: 'v1');
        await service.setVisibility(_home, 'asset', VrmVisibility.private);
        await f.sync.tick();
        expect(model('guest1'), isNull);
        expect(
          (await f.call(
            'POST',
            f.subscribePath(_home),
            principal: _guest,
            body: {},
          )).status,
          200,
        );
        expect(model('guest1'), isNull);
        await service.setVisibility(_home, 'asset', VrmVisibility.friends);
        await f.sync.tick();
        expect(model('guest1'), isNotNull);
        expect(model('guest2'), isNull);

        Future<void> switchModel() async {
          final next = live
              ? List.filled(VrmAssetLimits.chunkBytes + 2, 9)
              : [4, 5, 6, 7];
          await upload('asset-v2', next);
          final nextDigest = sha256.convert(next).toString();
          final nextProfile = (await registry.register(
            ownerId: _home,
            deviceId: 'owner-phone',
            kind: AvatarKind.vrm,
            modelId: nextDigest,
          )).value;
          expect(
            (await registry.enable(
              ownerId: _home,
              deviceId: 'owner-phone',
              avatarId: nextProfile.avatarId,
              expectedRevision: nextProfile.profileRev,
            )).isOk,
            isTrue,
          );
          await f.sync.tick();
          expect(model('guest1'), containsPair('sha256', nextDigest));
          capture('version-switched', version: 'v2');
          await service.setVisibility(_home, 'asset-v2', VrmVisibility.private);
          await f.sync.tick();
          expect(model('guest1'), isNull);
          capture('v2-sharing-closed', version: 'v2');
          await service.setVisibility(_home, 'asset-v2', VrmVisibility.friends);
          await f.sync.tick();
          expect(model('guest1'), containsPair('sha256', nextDigest));
          capture('v2-sharing-reopened', version: 'v2');
        }

        if (live) {
          final accounts = _TestAccounts();
          final router = Router();
          mountFriendshipRoutes(
            router,
            db: db,
            clock: f.clock,
            accounts: accounts,
            audit: InMemoryAuditLog(),
          );
          final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final serving = serve(
            http,
            Pipeline(
              router: router,
              authenticate: (req) => accounts.authenticate(
                req.headers['authorization']!.substring(7),
              ),
            ),
          );
          final listener = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final client = HttpClient();
          const limit = Duration(seconds: 25);
          addTearDown(() async {
            f.sink.viewer?.destroy();
            await listener.close();
            client.close(force: true);
            await http.close(force: true);
            await serving;
          });
          Future<void> mutate(
            String method,
            String route, {
            bool guest = false,
          }) async {
            final path = route.replaceAll(
              '{accountId}',
              guest ? _home : 'guest1',
            );
            final request = await client
                .open(method, '127.0.0.1', http.port, path)
                .timeout(limit);
            request.headers.set(
              'authorization',
              guest ? 'Bearer guest1' : 'Bearer owner_b',
            );
            final response = await request.close().timeout(limit);
            final body = await utf8.decoder
                .bind(response)
                .join()
                .timeout(limit);
            print('$method $path ${response.statusCode}');
            expect(response.statusCode, 200, reason: body);
          }

          final child = await Process.start(
            'flutter',
            [
              'test',
              '--no-pub',
              'test/street3d_screen_test.dart',
              '--plain-name',
              'live host friendship',
              '-r',
              'expanded',
            ],
            workingDirectory: '../client_flutter',
            runInShell: Platform.isWindows,
            environment: {
              'W7_LIVE_PORT': listener.port.toString(),
              'W7_FRIEND_HTTP_PORT': http.port.toString(),
            },
          );
          child.stdout.transform(utf8.decoder).listen(print);
          child.stderr.transform(utf8.decoder).listen(print);
          addTearDown(() {
            child.kill();
          });
          final socket = await listener.first.timeout(
            const Duration(seconds: 90),
          );
          f.sink.viewer = socket;
          final replies = StreamIterator(
            socket
                .cast<List<int>>()
                .transform(utf8.decoder)
                .transform(const LineSplitter()),
          );
          Future<void> ack(String stage) async {
            expect(await replies.moveNext().timeout(limit), isTrue);
            expect(replies.current, stage);
            print('page $stage');
          }

          Future<void> subscribe() async {
            expect(
              (await f.call(
                'POST',
                f.subscribePath(_home),
                principal: _guest,
                body: {},
              )).status,
              200,
            );
          }

          await subscribe();
          // v1 first: the page must actually download, register and report v1
          // ready before the host switches the shared model to v2.
          await f.sync.tick();
          expect(model('guest1'), containsPair('sha256', digest));
          capture('v1-shared', version: 'v1');
          await ack('v1-ready');
          await switchModel();
          for (final stage in ['downloading', 'visible']) {
            await ack(stage);
            await mutate('POST', Routes.friendBlock);
            authGeneration++;
            await f.sync.tick();
            capture('blocked', version: 'v2');
            await ack('revoked');
            await mutate('DELETE', Routes.friendBlock);
            await subscribe();
            capture('unblocked-still-hidden', version: 'v2');
            await ack('still-hidden');
            await mutate('POST', Routes.friendRequest, guest: true);
            await mutate('POST', Routes.friendAccept);
            authGeneration++;
            await f.sync.tick();
            capture('reaccepted', version: 'v2');
          }
          await ack('restored');
          socket.destroy();
          expect(await child.exitCode.timeout(limit), 0);
          expect(model('guest2'), isNull);
          expect(
            (await store.ownerBytes(_home)).value,
            live ? VrmAssetLimits.chunkBytes * 2 + 3 : data.length + 4,
          );
          return;
        }
        await switchModel();
        capture('initial-shared', version: 'v2');
        final owner = FriendshipService(
          actorId: AccountId.parse(_home),
          database: db,
          clock: f.clock,
        );
        final guest = FriendshipService(
          actorId: AccountId.parse('guest1'),
          database: db,
          clock: f.clock,
        );
        expect((await owner.block(AccountId.parse('guest1'))).isOk, isTrue);
        authGeneration++;
        await f.sync.tick();
        capture('blocked', version: 'v2');
        expect(model('guest1'), isNull);
        expect(model('guest2'), isNull);
        expect((await owner.unblock(AccountId.parse('guest1'))).isOk, isTrue);
        await f.sync.tick();
        capture('unblocked-still-hidden', version: 'v2');
        expect(model('guest1'), isNull);
        expect(model('guest2'), isNull);
        expect(
          (await f.call(
            'POST',
            f.subscribePath(_home),
            principal: _guest,
            body: {},
          )).status,
          200,
        );
        expect(model('guest1'), isNull);
        capture('resubscribed-still-hidden', version: 'v2');
        expect((await guest.request(AccountId.parse(_home))).isOk, isTrue);
        expect((await owner.accept(AccountId.parse('guest1'))).isOk, isTrue);
        authGeneration++;
        await f.sync.tick();
        capture('reaccepted', version: 'v2');
        expect(model('guest1'), isNotNull);
        final output = Platform.environment['W7_ROOM_FRAMES'];
        if (output != null) {
          await File(output).writeAsString(jsonEncode(captures));
        }
        expect((await store.ownerBytes(_home)).value, 7);
        expect((await store.readBytes(_home, 'asset-v2')).valueOrNull, [
          4,
          5,
          6,
          7,
        ]);
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test('stationary indoor viewer loses model on next full frame', () async {
      var shared = true;
      f.sync.roomModel = (viewer, resident) async =>
          shared && viewer == 'guest1' && resident == 'owner_b'
          ? {
              'ownerId': resident,
              'assetId': 'm',
              'sha256': 'a' * 64,
              'sizeBytes': 128,
            }
          : null;
      await f.visit('guest1', VisitLocation.indoor);
      final entered = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _guest,
        body: {},
      );
      expect(entered.status, 200);
      await f.sync.tick();
      WorldSnapshotFrame latest(String viewer) =>
          f.sink.snapshots(viewer, _home, home: true).last;
      final before = latest('guest1');
      await f.sync.tick();
      expect(latest('guest1').seq, before.seq);
      expect(before.residents.any((r) => r['publicVrm'] != null), isTrue);
      expect(
        latest('owner_b').residents.every((r) => r['publicVrm'] == null),
        isTrue,
      );
      shared = false;
      await f.sync.tick();
      final after = latest('guest1');
      expect(after.seq, greaterThan(before.seq));
      expect(after.residents.every((r) => r['publicVrm'] == null), isTrue);
      await f.sync.tick();
      expect(latest('guest1').seq, after.seq);
      shared = true;
      await f.sync.tick();
      expect(
        latest('guest1').residents.any((r) => r['publicVrm'] != null),
        isTrue,
      );
    });

    test('主人与有效室内访客：初始与增量帧同 seq、同居民/位置/门', () async {
      await f.visit('guest1', VisitLocation.indoor);
      final enteredGuest = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _guest,
        body: {},
      );
      expect(enteredGuest.status, 200);
      await f.sync.tick();

      var ownerFrame = f.sink.snapshots('owner_b', _home, home: true).last;
      var guestFrame = f.sink.snapshots('guest1', _home, home: true).last;
      expect(ownerFrame.seq, guestFrame.seq);
      expect(_scene(ownerFrame), _scene(guestFrame));
      expect(ownerFrame.residents.map((r) => r['residentId']).toSet(), {
        'owner_b',
        'guest1',
      });

      // 访客跨房：R3/W3 换房须经可通行门洞——先开 ldk_corridor 门，再提交
      // 室内行走意图（ldk → corridor）→ walk tick → sync tick。
      final seqBefore = ownerFrame.seq;
      final opened = await f.call(
        'POST',
        Routes.worldSpaceDoor
            .replaceFirst('{spaceId}', _home)
            .replaceFirst('{doorId}', 'ldk_corridor'),
        principal: _owner,
        body: {'open': true},
      );
      expect(opened.status, 200, reason: '${opened.json}');
      final walked = await f.call(
        'POST',
        f.walkPath(_home),
        principal: _guest,
        body: {
          'move': {'dx': 0, 'dz': 0},
          'cellId': 'corridor',
          'location': 'indoor',
          'seq': 1,
        },
      );
      expect(walked.status, 200, reason: '${walked.json}');
      await f.walks.tick();
      await f.sync.tick();

      ownerFrame = f.sink.snapshots('owner_b', _home, home: true).last;
      guestFrame = f.sink.snapshots('guest1', _home, home: true).last;
      expect(ownerFrame.seq, greaterThan(seqBefore));
      expect(ownerFrame.seq, guestFrame.seq);
      expect(_scene(ownerFrame), _scene(guestFrame));
      Map<String, Object?> guestView(WorldSnapshotFrame frame) =>
          frame.residents.firstWhere((r) => r['residentId'] == 'guest1');
      expect(guestView(ownerFrame)['cellId'], 'corridor');
      expect(guestView(guestFrame)['cellId'], 'corridor');
      expect(guestView(ownerFrame)['location'], 'indoor');
    });

    test('晚入访客：初始全量快照已含当前状态，随后与主人同 seq 收敛', () async {
      // 主人先经 arch 换到 gallery（R3/W3：ldk→gallery 有常开拱洞，允许换房）。
      final walked = await f.call(
        'POST',
        f.walkPath(_home),
        principal: _owner,
        body: {
          'move': {'dx': 0, 'dz': 0},
          'cellId': 'gallery',
          'location': 'indoor',
          'seq': 1,
        },
      );
      expect(walked.status, 200, reason: '${walked.json}');
      await f.walks.tick();
      await f.sync.tick();

      // 访客在主人已移动之后才获得邀请、进入并订阅（晚入）。
      await f.visit('guest1', VisitLocation.indoor);
      final enteredGuest = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _guest,
        body: {},
      );
      expect(enteredGuest.status, 200);
      final late = f.sink.snapshots('guest1', _home, home: true).single;
      expect(late.home, isTrue);
      expect(late.full, isTrue);
      final ownerInLate = late.residents.firstWhere(
        (r) => r['residentId'] == 'owner_b',
      );
      expect(ownerInLate['cellId'], 'gallery');

      // 后续变化：主人换到 master（gallery→master 的铰链门先打开），晚入访客
      // 与主人收到同 seq 同一视图。
      final openedMaster = await f.call(
        'POST',
        Routes.worldSpaceDoor
            .replaceFirst('{spaceId}', _home)
            .replaceFirst('{doorId}', 'master'),
        principal: _owner,
        body: {'open': true},
      );
      expect(openedMaster.status, 200, reason: '${openedMaster.json}');
      f.clock.advance(const Duration(milliseconds: 250));
      final moved = await f.call(
        'POST',
        f.walkPath(_home),
        principal: _owner,
        body: {
          'move': {'dx': 0, 'dz': 0},
          'cellId': 'master',
          'location': 'indoor',
          'seq': 2,
        },
      );
      expect(moved.status, 200, reason: '${moved.json}');
      await f.walks.tick();
      await f.sync.tick();
      final ownerFrame = f.sink.snapshots('owner_b', _home, home: true).last;
      final guestFrame = f.sink.snapshots('guest1', _home, home: true).last;
      expect(ownerFrame.seq, guestFrame.seq);
      expect(_scene(ownerFrame), _scene(guestFrame));
      expect(
        guestFrame.residents.firstWhere(
          (r) => r['residentId'] == 'owner_b',
        )['cellId'],
        'master',
      );
    });

    test('切片未变时不发重复帧', () async {
      await f.sync.tick();
      final before = f.sink.snapshots('owner_b', _home, home: true).length;
      f.clock.advance(const Duration(milliseconds: 250));
      await f.sync.tick();
      await f.sync.tick();
      expect(f.sink.snapshots('owner_b', _home, home: true).length, before);
    });
  });

  group('访客上限 ≤4 与同屏 ≤8', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.call('POST', f.enterPath(_home), principal: _owner, body: {});
    });

    test('第 5 位访客被拒（conflict + 容量审计）；结束一位后可再接待', () async {
      for (final guest in ['guest1', 'guest2', 'guest3', 'guest4']) {
        await f.registerGuest(guest);
        final visit = await f.visit(guest, VisitLocation.indoor);
        expect(visit.isActive, isTrue);
      }
      await f.registerGuest('guest5');
      f.policy.befriend('guest5', 'owner_b');
      final token = (await f.presence.grantInvitation(
        hostOwnerId: 'owner_b',
        visitorId: 'guest5',
      )).value;
      final fifth = await f.presence.requestVisit(
        visitorId: 'guest5',
        hostOwnerId: 'owner_b',
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      expect(fifth.isErr, isTrue);
      expect(fifth.failureOrNull?.code, FailureCode.conflict);
      expect(fifth.failureOrNull?.message, contains('capacity'));
      final audit = await f.presence.events(hostOwnerId: 'owner_b');
      expect(
        audit.map((event) => event.action),
        contains(PresenceEventAction.visitCapacityRejected),
      );

      // 主人结束一位访客后容量释放，第 5 位可进入。
      final active = await f.presence.activeVisits('owner_b');
      expect(active, hasLength(4));
      final ended = await f.presence.endVisit(active.first.visitId);
      expect(ended.isOk, isTrue);
      final retry = await f.presence.requestVisit(
        visitorId: 'guest5',
        hostOwnerId: 'owner_b',
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      expect(retry.isOk, isTrue, reason: retry.failureOrNull?.message);

      // 无有效拜访的陌生人 enterHome 仍被门锁拒绝（403）。
      final deniedEnter = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _stranger,
        body: {},
      );
      expect(deniedEnter.status, 403);
    });

    test('同屏 ≤8：主人 + 4 访客 + 6 AI 居民 → 室内帧固定 8 人且两端一致', () async {
      // 6 个 AI 居民先在场（updatedAt 较早），4 位访客随后进入（较新）。
      for (var i = 0; i < 6; i++) {
        final ai = 'ai$i';
        final reg = await f.presence.registerResident(
          residentId: ai,
          homeSpaceId: _home,
        );
        expect(reg.isOk, isTrue);
        final moved = await f.presence.move(
          residentId: ai,
          spaceId: _home,
          position: Position(-2.0 + i, 0, 1),
          motion: PresenceMotion.idle,
          location: VisitLocation.indoor,
          cellId: 'ldk',
        );
        expect(moved.isOk, isTrue);
      }
      f.clock.advance(const Duration(seconds: 1));
      for (var i = 1; i <= 4; i++) {
        final guest = 'guest$i';
        await f.registerGuest(guest);
        await f.visit(guest, VisitLocation.indoor);
        final entered = await f.enterAs(guest, _home);
        expect(entered.status, 200);
      }
      await f.sync.tick();
      final ownerFrame = f.sink.snapshots('owner_b', _home, home: true).last;
      final guestFrame = f.sink.snapshots('guest1', _home, home: true).last;
      expect(ownerFrame.residents, hasLength(maxWorldHomeResidentsPerSnapshot));
      expect(maxWorldHomeResidentsPerSnapshot, 8);
      expect(_scene(ownerFrame), _scene(guestFrame));
      final ids = ownerFrame.residents.map((r) => r['residentId']).toSet();
      expect(
        ids,
        containsAll(['owner_b', 'guest1', 'guest2', 'guest3', 'guest4']),
      );
      expect(ids.where((id) => '$id'.startsWith('ai')), hasLength(3));
    });
  });

  group('宿主离线冻结标时', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      await f.visit('guest1', VisitLocation.indoor);
      expect(
        (await f.call(
          'POST',
          f.enterPath(_home),
          principal: _owner,
          body: {},
        )).status,
        200,
      );
      expect(
        (await f.call(
          'POST',
          f.enterPath(_home),
          principal: _guest,
          body: {},
        )).status,
        200,
      );
      await f.sync.tick();
    });

    test('离线：下一 tick 发出 frozen 帧（frozenSince=离线时刻），位置不再推进；恢复后解除', () async {
      final before = f.sink.snapshots('owner_b', _home, home: true).last;
      final beforeCount = f.sink.snapshots('owner_b', _home, home: true).length;
      expect(before.frozen, isFalse);

      f.clock.advance(const Duration(seconds: 5));
      final offlineAt = f.clock.now().toUtc();
      await f.presence.setOnline(false);
      expect(f.presence.isOnline, isFalse);
      expect(f.presence.frozenSince, offlineAt);
      await f.sync.tick();

      final frozen = f.sink.snapshots('owner_b', _home, home: true).last;
      expect(frozen.seq, greaterThan(before.seq));
      expect(frozen.frozen, isTrue);
      expect(frozen.frozenSince, offlineAt.millisecondsSinceEpoch);
      expect(frozen.tServer, f.clock.now().millisecondsSinceEpoch);
      expect(
        f.sink.snapshots('owner_b', _home, home: true).length,
        beforeCount + 1,
      );

      // 离线期间 move 被拒（冻结不补造位移）；无变化的 tick 不重复发帧。
      final denied = await f.presence.move(
        residentId: 'guest1',
        spaceId: _home,
        position: const Position(4, 0, 4),
        motion: PresenceMotion.walk,
      );
      expect(denied.isErr, isTrue);
      expect(denied.failureOrNull?.code, FailureCode.unavailable);
      await f.sync.tick();
      final stillFrozen = f.sink.snapshots('owner_b', _home, home: true);
      expect(stillFrozen.length, beforeCount + 1);
      expect(stillFrozen.last.residents, frozen.residents);

      // 两端都收到同一冻结帧。
      final guestFrozen = f.sink
          .snapshots('guest1', _home, home: true)
          .lastWhere((s) => s.seq == frozen.seq);
      expect(guestFrozen.frozen, isTrue);
      expect(guestFrozen.frozenSince, offlineAt.millisecondsSinceEpoch);

      // 恢复在线：下一 tick 发出 frozen=false，冻结标记清除。
      await f.presence.setOnline(true);
      await f.sync.tick();
      final resumed = f.sink.snapshots('owner_b', _home, home: true).last;
      expect(resumed.frozen, isFalse);
      expect(resumed.frozenSince, isNull);
      expect(resumed.seq, greaterThan(frozen.seq));
    });
  });

  group('切号与连接关闭', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      await f.visit('guest1', VisitLocation.indoor);
      expect(
        (await f.call(
          'POST',
          f.enterPath(_home),
          principal: _owner,
          body: {},
        )).status,
        200,
      );
    });

    test('同一设备换账号：旧账号订阅被清掉，不残留、不跨号投递', () async {
      expect(f.sync.homeSubscriberCount, 1);
      // 同设备改为 guest1 订阅（新账号）。
      const switched = Principal(accountId: 'guest1', deviceId: 'owner-phone');
      final sub = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: switched,
        body: {},
      );
      expect(sub.status, 200);
      expect(f.sync.homeSubscriberCount, 1);

      // 触发变化：只投递给切换后的 guest1，不再投递给 owner_b。
      final beforeOwner = f.sink.snapshots('owner_b', _home, home: true).length;
      final doorPath = Routes.worldSpaceDoor
          .replaceFirst('{spaceId}', _home)
          .replaceFirst('{doorId}', 'front');
      final opened = await f.call(
        'POST',
        doorPath,
        principal: _owner,
        body: {'open': true},
      );
      expect(opened.status, 200);
      await f.sync.tick();
      expect(
        f.sink.snapshots('owner_b', _home, home: true).length,
        beforeOwner,
      );
      expect(
        f.sink
            .snapshots('guest1', _home, home: true)
            .last
            .doors
            .single['state'],
        'open',
      );
    });

    test('连接关闭同时剪掉 watch 与室内订阅', () async {
      final watched = await f.call(
        'POST',
        Routes.worldWatch,
        principal: _owner,
        body: {
          'spaceIds': ['street'],
        },
      );
      expect(watched.status, 200);
      expect(f.sync.watchCount, 1);
      expect(f.sync.homeSubscriberCount, 1);
      f.sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone');
      expect(f.sync.watchCount, 0);
      expect(f.sync.homeSubscriberCount, 0);
    });
  });
}
