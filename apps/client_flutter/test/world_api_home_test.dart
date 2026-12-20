import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

Map<String, Object?> _layout() => {
  'spaceId': 'alice',
  'version': 1,
  'style': 'forest',
  'mainColor': '#11aa33',
  'rooms': [
    {
      'roomId': 'living',
      'name': '客厅',
      'furniture': [
        {
          'itemId': 'item-0',
          'assetId': 'preset:sofa',
          'x': 1,
          'y': 0,
          'z': 2,
          'rotation': 0.5,
        },
      ],
    },
  ],
  'updatedAt': '2026-11-17T00:00:00.000Z',
};

Map<String, Object?> _position({String id = 'ai'}) => {
  'residentId': id,
  'spaceId': 'alice',
  'position': {'x': 1.0, 'y': 0.0, 'z': 2.0},
  'motion': 'idle',
  'updatedAt': '2026-12-17T00:00:00.000Z',
};

Map<String, Object?> _homeEntry() => {
  'layout': _layout(),
  'positions': [_position()],
  'doors': [
    {'doorId': 'front', 'state': 'closed', 'revision': 0},
  ],
};

Map<String, Object?> _receiptJson() => {
  'spaceId': 'alice',
  'epoch': 'ep-1',
  'seq': 7,
  'tServer': 1200,
  'full': true,
  'reset': false,
  'replayed': 2,
  'gap': false,
  'frozen': true,
  'frozenSince': 900,
};

Map<String, Object?> _revocationJson() => {
  'spaceId': 'alice',
  'visitorId': 'bob',
  'revokedInvitations': 1,
  'endedVisitIds': ['visit-1', 'visit-2'],
};

void main() {
  group('WorldSubscriptionReceipt 解析', () {
    test('完整回执解析（含 frozenSince）', () {
      final receipt = WorldSubscriptionReceipt.fromJson(_receiptJson());
      expect(receipt.spaceId, 'alice');
      expect(receipt.epoch, 'ep-1');
      expect(receipt.seq, 7);
      expect(receipt.tServer, 1200);
      expect(receipt.full, isTrue);
      expect(receipt.reset, isFalse);
      expect(receipt.replayed, 2);
      expect(receipt.gap, isFalse);
      expect(receipt.frozen, isTrue);
      expect(receipt.frozenSince, 900);
    });

    test('未冻结时 frozenSince 缺省为 null；reset/gap/replayed 保留', () {
      final receipt = WorldSubscriptionReceipt.fromJson({
        ..._receiptJson(),
        'frozen': false,
        'frozenSince': null,
        'reset': true,
        'gap': true,
        'replayed': 0,
      });
      expect(receipt.frozen, isFalse);
      expect(receipt.frozenSince, isNull);
      expect(receipt.reset, isTrue);
      expect(receipt.gap, isTrue);
      expect(receipt.replayed, 0);
      expect(receipt.full, isTrue);
    });

    test('缺任一必填字段拒绝', () {
      for (final key in <String>[
        'spaceId',
        'epoch',
        'seq',
        'tServer',
        'full',
        'reset',
        'replayed',
        'gap',
        'frozen',
      ]) {
        final payload = _receiptJson()..remove(key);
        expect(
          () => WorldSubscriptionReceipt.fromJson(payload),
          throwsFormatException,
          reason: 'missing $key',
        );
      }
    });

    test('类型/取值非法拒绝', () {
      final bad = <Object?>[
        null,
        'alice',
        {..._receiptJson(), 'spaceId': ''},
        {..._receiptJson(), 'spaceId': 'x' * 65},
        {..._receiptJson(), 'epoch': ''},
        {..._receiptJson(), 'epoch': 7},
        {..._receiptJson(), 'epoch': 'e' * 65},
        {..._receiptJson(), 'seq': -1},
        {..._receiptJson(), 'seq': '7'},
        {..._receiptJson(), 'tServer': 'now'},
        // full 必须为 true。
        {..._receiptJson(), 'full': false},
        {..._receiptJson(), 'full': 'true'},
        {..._receiptJson(), 'reset': 'no'},
        {..._receiptJson(), 'replayed': -1},
        {..._receiptJson(), 'gap': 0},
        {..._receiptJson(), 'frozen': 'yes'},
        {..._receiptJson(), 'frozenSince': -1},
        {..._receiptJson(), 'frozenSince': '900'},
        // frozenSince 只随 frozen=true 出现。
        {..._receiptJson(), 'frozen': false},
      ];
      for (final payload in bad) {
        expect(
          () => WorldSubscriptionReceipt.fromJson(payload),
          throwsFormatException,
          reason: '$payload',
        );
      }
    });
  });

  group('WorldInvitationRevocation 解析', () {
    test('完整回执解析', () {
      final revocation = WorldInvitationRevocation.fromJson(_revocationJson());
      expect(revocation.spaceId, 'alice');
      expect(revocation.visitorId, 'bob');
      expect(revocation.revokedInvitations, 1);
      expect(revocation.endedVisitIds, ['visit-1', 'visit-2']);
    });

    test('幂等空结果（0 个邀请、无结束拜访）合法', () {
      final revocation = WorldInvitationRevocation.fromJson({
        ..._revocationJson(),
        'revokedInvitations': 0,
        'endedVisitIds': <Object?>[],
      });
      expect(revocation.revokedInvitations, 0);
      expect(revocation.endedVisitIds, isEmpty);
    });

    test('缺任一必填字段拒绝', () {
      for (final key in <String>[
        'spaceId',
        'visitorId',
        'revokedInvitations',
        'endedVisitIds',
      ]) {
        final payload = _revocationJson()..remove(key);
        expect(
          () => WorldInvitationRevocation.fromJson(payload),
          throwsFormatException,
          reason: 'missing $key',
        );
      }
    });

    test('类型/取值非法拒绝', () {
      final bad = <Object?>[
        null,
        {'spaceId': 'alice'},
        {..._revocationJson(), 'spaceId': ''},
        {..._revocationJson(), 'spaceId': 'x' * 65},
        {..._revocationJson(), 'visitorId': ''},
        {..._revocationJson(), 'visitorId': 7},
        {..._revocationJson(), 'visitorId': 'v' * 65},
        {..._revocationJson(), 'revokedInvitations': -1},
        {..._revocationJson(), 'revokedInvitations': '1'},
        {..._revocationJson(), 'endedVisitIds': 'visit-1'},
        {
          ..._revocationJson(),
          'endedVisitIds': [7],
        },
        {
          ..._revocationJson(),
          'endedVisitIds': [''],
        },
        {
          ..._revocationJson(),
          'endedVisitIds': ['v' * 65],
        },
      ];
      for (final payload in bad) {
        expect(
          () => WorldInvitationRevocation.fromJson(payload),
          throwsFormatException,
          reason: '$payload',
        );
      }
    });
  });

  group('WorldHomeEntry 可选字段解析', () {
    test('旧宿主无新字段：布局/居民/门照旧，新字段为 null/false', () {
      final entry = WorldHomeEntry.fromJson(_homeEntry());
      expect(entry.layout.spaceId, 'alice');
      expect(entry.positions.single.residentId, 'ai');
      expect(entry.doors.single.doorId, 'front');
      expect(entry.epoch, isNull);
      expect(entry.seq, isNull);
      expect(entry.tServer, isNull);
      expect(entry.frozen, isFalse);
      expect(entry.frozenSince, isNull);
    });

    test('新字段 epoch/seq/tServer/frozen/frozenSince 解析', () {
      final entry = WorldHomeEntry.fromJson({
        ..._homeEntry(),
        'epoch': 'ep-1',
        'seq': 4,
        'tServer': 5000,
        'frozen': true,
        'frozenSince': 4800,
      });
      expect(entry.epoch, 'ep-1');
      expect(entry.seq, 4);
      expect(entry.tServer, 5000);
      expect(entry.frozen, isTrue);
      expect(entry.frozenSince, 4800);
      expect(entry.positions.single.motion, 'idle');
      expect(entry.doors.single.state, 'closed');

      final online = WorldHomeEntry.fromJson({
        ..._homeEntry(),
        'frozen': false,
      });
      expect(online.frozen, isFalse);
      expect(online.frozenSince, isNull);
    });

    test('可选字段类型/取值非法拒绝', () {
      final bad = <Object?>[
        null,
        // 既有必填结构仍然严格：缺 layout 整份拒绝（positions/doors 沿用旧口径：
        // 非数组视为空列表，保持 deleted-safe）。
        {..._homeEntry()}..remove('layout'),
        {..._homeEntry(), 'epoch': ''},
        {..._homeEntry(), 'epoch': 7},
        {..._homeEntry(), 'epoch': 'e' * 65},
        {..._homeEntry(), 'seq': -1},
        {..._homeEntry(), 'seq': '4'},
        {..._homeEntry(), 'tServer': 'now'},
        {..._homeEntry(), 'frozen': 'yes'},
        {..._homeEntry(), 'frozenSince': -1},
        {..._homeEntry(), 'frozenSince': '4800'},
        // frozenSince 只随 frozen=true 出现。
        {..._homeEntry(), 'frozenSince': 4800},
        {..._homeEntry(), 'frozen': false, 'frozenSince': 4800},
      ];
      for (final payload in bad) {
        expect(
          () => WorldHomeEntry.fromJson(payload),
          throwsFormatException,
          reason: '$payload',
        );
      }
    });
  });

  group('WorldApi subscribeHome / revokeInvitation', () {
    late HttpServer server;
    late HostConnection connection;
    late WorldApi api;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      connection = HostConnection(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'fixture',
      );
      api = WorldApi(connection);
    });

    tearDown(() async {
      await connection.close();
      await server.close(force: true);
    });

    test(
      'subscribeHome POSTs the exact route/body and parses the receipt',
      () async {
        final requests = <(String, String, String?, Map<String, Object?>?)>[];
        server.listen((r) async {
          final raw = await utf8.decoder.bind(r).join();
          requests.add((
            r.method,
            r.uri.path,
            r.headers[HttpHeaders.authorizationHeader]?.single,
            raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>,
          ));
          r.response.write(jsonEncode(_receiptJson()));
          await r.response.close();
        });

        final receipt = await api.subscribeHome(
          spaceId: 'alice',
          afterSeq: 3,
          epoch: 'ep-1',
        );
        expect(receipt.spaceId, 'alice');
        expect(receipt.epoch, 'ep-1');
        expect(receipt.seq, 7);
        expect(receipt.tServer, 1200);
        expect(receipt.full, isTrue);
        expect(receipt.reset, isFalse);
        expect(receipt.replayed, 2);
        expect(receipt.gap, isFalse);
        expect(receipt.frozen, isTrue);
        expect(receipt.frozenSince, 900);

        expect(requests, hasLength(1));
        final (method, path, bearer, body) = requests.single;
        expect(method, 'POST');
        expect(
          path,
          Routes.worldSpaceHomeSubscribe.replaceFirst('{spaceId}', 'alice'),
        );
        expect(bearer, 'Bearer fixture');
        expect(body, {'afterSeq': 3, 'epoch': 'ep-1'});
      },
    );

    test('subscribeHome omits absent cursors from the body', () async {
      final requests = <(String, String, Map<String, Object?>?)>[];
      server.listen((r) async {
        final raw = await utf8.decoder.bind(r).join();
        requests.add((
          r.method,
          r.uri.path,
          raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>,
        ));
        r.response.write(jsonEncode(_receiptJson()));
        await r.response.close();
      });

      await api.subscribeHome(spaceId: 'alice');
      expect(requests, hasLength(1));
      expect(requests.single.$1, 'POST');
      expect(requests.single.$3, <String, Object?>{});
    });

    test(
      'revokeInvitation DELETEs the exact route and parses the receipt',
      () async {
        final requests = <(String, String, String?, String)>[];
        server.listen((r) async {
          final raw = await utf8.decoder.bind(r).join();
          requests.add((
            r.method,
            r.uri.path,
            r.headers[HttpHeaders.authorizationHeader]?.single,
            raw,
          ));
          r.response.write(jsonEncode(_revocationJson()));
          await r.response.close();
        });

        final revocation = await api.revokeInvitation(
          spaceId: 'alice',
          visitorId: 'bob',
        );
        expect(revocation.spaceId, 'alice');
        expect(revocation.visitorId, 'bob');
        expect(revocation.revokedInvitations, 1);
        expect(revocation.endedVisitIds, ['visit-1', 'visit-2']);

        expect(requests, hasLength(1));
        final (method, path, bearer, raw) = requests.single;
        expect(method, 'DELETE');
        expect(
          path,
          Routes.worldSpaceInvitationRevoke
              .replaceFirst('{spaceId}', 'alice')
              .replaceFirst('{visitorId}', 'bob'),
        );
        expect(bearer, 'Bearer fixture');
        expect(raw, isEmpty);
      },
    );

    test('invalid receipts are rejected as FormatException', () async {
      server.listen((r) async {
        await r.drain<void>();
        r.response.write(jsonEncode({'spaceId': 'alice'}));
        await r.response.close();
      });

      await expectLater(
        api.subscribeHome(spaceId: 'alice'),
        throwsFormatException,
      );
      await expectLater(
        api.revokeInvitation(spaceId: 'alice', visitorId: 'bob'),
        throwsFormatException,
      );
    });

    test(
      'subscribeHome/revokeInvitation validate locally and send no request',
      () async {
        var requests = 0;
        server.listen((r) async {
          requests += 1;
          await r.drain<void>();
          r.response.write(jsonEncode(_receiptJson()));
          await r.response.close();
        });

        await expectLater(
          api.subscribeHome(spaceId: 'alice', afterSeq: -1),
          throwsFormatException,
        );
        await expectLater(
          api.subscribeHome(spaceId: 'alice', epoch: ''),
          throwsFormatException,
        );
        await expectLater(
          api.subscribeHome(spaceId: 'alice', epoch: 'e' * 65),
          throwsFormatException,
        );
        await expectLater(
          api.subscribeHome(spaceId: ''),
          throwsFormatException,
        );
        await expectLater(
          api.revokeInvitation(spaceId: 'alice', visitorId: 'bad/id'),
          throwsFormatException,
        );
        await expectLater(
          api.revokeInvitation(spaceId: 'alice', visitorId: ''),
          throwsFormatException,
        );
        await expectLater(
          api.revokeInvitation(spaceId: 'alice', visitorId: 'v' * 65),
          throwsFormatException,
        );
        await expectLater(
          api.revokeInvitation(spaceId: '', visitorId: 'bob'),
          throwsFormatException,
        );
        expect(requests, 0);
      },
    );

    test(
      'subscribeHome/revokeInvitation never retry authentication on a 401',
      () async {
        await connection.close();
        var requests = 0;
        server.listen((r) async {
          await r.drain<void>();
          requests += 1;
          r.response.statusCode = 401;
          r.response.write('{"error":"unauthenticated"}');
          await r.response.close();
        });
        var renewals = 0;
        final renewed = HostConnection(
          Uri.parse('http://127.0.0.1:${server.port}'),
          'stale',
          onUnauthorized: () async {
            renewals += 1;
            return true;
          },
        );
        try {
          final renewedApi = WorldApi(renewed);
          await expectLater(
            renewedApi.subscribeHome(spaceId: 'alice'),
            throwsA(
              isA<HostRequestException>().having(
                (error) => error.failure.code,
                'code',
                FailureCode.unauthenticated,
              ),
            ),
          );
          await expectLater(
            renewedApi.revokeInvitation(spaceId: 'alice', visitorId: 'bob'),
            throwsA(
              isA<HostRequestException>().having(
                (error) => error.failure.code,
                'code',
                FailureCode.unauthenticated,
              ),
            ),
          );
          expect(requests, 2);
          expect(renewals, 0);
        } finally {
          await renewed.close();
        }
      },
    );

    test(
      'interactDoor reads deferred/pendingClose and a 403 locked denial',
      () async {
        var calls = 0;
        server.listen((r) async {
          calls += 1;
          await r.drain<void>();
          if (calls == 1) {
            r.response.write(
              jsonEncode({
                'doorState': {
                  'doorId': 'front',
                  'state': 'open',
                  'revision': 4,
                  'updatedAt': '2026-12-17T00:00:00.000Z',
                },
                // Host also mirrors the deferred close at the top level.
                'deferred': true,
                'pendingClose': true,
              }),
            );
          } else {
            r.response.statusCode = 403;
            r.response.write(
              jsonEncode({
                'error': 'door_locked',
                'doorState': {'doorId': 'front', 'state': 'locked'},
              }),
            );
          }
          await r.response.close();
        });

        final deferred = await api.interactDoor(
          spaceId: 'alice',
          doorId: 'front',
          open: false,
        );
        expect(deferred.state, 'open');
        expect(deferred.revision, 4);
        expect(deferred.pendingClose, isTrue);

        final denied = await api.interactDoor(
          spaceId: 'alice',
          doorId: 'front',
          open: true,
        );
        expect(denied.state, 'locked');
        expect(denied.revision, 0);
        expect(denied.pendingClose, isFalse);
        expect(calls, 2);
      },
    );
  });

  group('R3/W3 门 revision/pendingClose 防御式解析', () {
    test('WorldDoorState 读取 revision/pendingClose，缺省保持旧形状', () {
      final latest = WorldDoorState.fromJson({
        'doorId': 'front',
        'state': 'open',
        'revision': 7,
        'pendingClose': true,
        'updatedAt': '2026-12-17T00:00:00.000Z',
        'reason': 'doorway_occupied',
      });
      expect(latest.revision, 7);
      expect(latest.pendingClose, isTrue);
      expect(latest.reason, 'doorway_occupied');

      final legacy = WorldDoorState.fromJson({
        'doorId': 'front',
        'state': 'closed',
      });
      expect(legacy.revision, 0);
      expect(legacy.pendingClose, isFalse);
      expect(legacy.reason, isNull);

      for (final bad in <Map<String, Object?>>[
        {'doorId': 'front', 'state': 'open', 'revision': -1},
        {'doorId': 'front', 'state': 'open', 'revision': '3'},
        {'doorId': 'front', 'state': 'open', 'pendingClose': 'yes'},
        {'doorId': 'front', 'state': 'open', 'pendingClose': 1},
      ]) {
        expect(
          () => WorldDoorState.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });

    test('WorldDoor 读取快照门项 revision/pendingClose 并兼容旧宿主', () {
      final door = WorldDoor.fromJson({
        'doorId': 'front',
        'state': 'open',
        'revision': 3,
        'pendingClose': true,
      });
      expect(door.revision, 3);
      expect(door.pendingClose, isTrue);
      expect(door.toJson(), {
        'doorId': 'front',
        'state': 'open',
        'revision': 3,
        'pendingClose': true,
      });

      final legacy = WorldDoor.fromJson({'doorId': 'front', 'state': 'closed'});
      expect(legacy.revision, 0);
      expect(legacy.pendingClose, isFalse);
      expect(legacy.toJson(), {'doorId': 'front', 'state': 'closed'});

      for (final bad in <Object?>[
        {'doorId': 'front', 'state': 'open', 'revision': -2},
        {'doorId': 'front', 'state': 'open', 'revision': 1.5},
        {'doorId': 'front', 'state': 'open', 'pendingClose': 'true'},
      ]) {
        expect(() => WorldDoor.fromJson(bad), throwsFormatException);
      }
    });

    test('WorldSnapshot 首页帧携带门 revision/pendingClose；非法门整帧拒绝', () {
      final snap = WorldSnapshot.fromJson({
        'spaceId': 'alice',
        'epoch': 'ep-1',
        'seq': 8,
        'tServer': 1300,
        'full': true,
        'home': true,
        'residents': <Object?>[],
        'doors': [
          {'doorId': 'front', 'state': 'open', 'revision': 5},
          {
            'doorId': 'back',
            'state': 'open',
            'revision': 5,
            'pendingClose': true,
          },
        ],
      });
      expect(snap.home, isTrue);
      expect(snap.doors.map((d) => d.revision).toList(), [5, 5]);
      expect(snap.doors.last.pendingClose, isTrue);

      expect(
        () => WorldSnapshot.fromJson({
          'spaceId': 'alice',
          'epoch': 'ep-1',
          'seq': 9,
          'tServer': 1301,
          'full': true,
          'home': true,
          'residents': <Object?>[],
          'doors': [
            {'doorId': 'front', 'state': 'open', 'revision': -1},
          ],
        }),
        throwsFormatException,
      );
    });
  });

  group('R3/W5 交互 / 心跳 / 恢复 / 锁门', () {
    late HttpServer server;
    late HostConnection connection;
    late WorldApi api;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      connection = HostConnection(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'fixture',
      );
      api = WorldApi(connection);
    });

    tearDown(() async {
      await connection.close();
      await server.close(force: true);
    });

    test('interact POSTs the exact whitelist body and parses success/rejection', () async {
      final requests = <(String, String, Map<String, Object?>?)>[];
      server.listen((r) async {
        final raw = await utf8.decoder.bind(r).join();
        requests.add((
          r.method,
          r.uri.path,
          raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>,
        ));
        switch (requests.length) {
          case 1:
            r.response.write(
              jsonEncode({
                'commandId': 'w5-1',
                'action': 'seat.sit',
                'objectId': 'furn:seat-1',
                'objectRevision': 4,
                'state': 'occupied',
                'phase': 'completed',
                'claimId': 'claim-1',
                'landing': {
                  'roomId': 'ldk',
                  'x': 1.5,
                  'z': -2.0,
                  'yaw': 0.25,
                },
                'layoutVersion': 2,
                'duplicate': true,
              }),
            );
          case 2:
            r.response.statusCode = 409;
            r.response.write(
              jsonEncode({
                'error': 'conflict',
                'reason': 'seat_occupied',
                'objectRevision': 3,
                'layoutVersion': 2,
              }),
            );
          default:
            r.response.statusCode = 403;
            r.response.write(
              jsonEncode({'error': 'forbidden', 'reason': 'blocked'}),
            );
        }
        await r.response.close();
      });

      final done = await api.interact(
        spaceId: 'alice',
        commandId: 'w5-1',
        action: 'seat.sit',
        objectId: 'furn:seat-1',
        slotId: '0',
        expectedObjectRevision: 1,
        layoutVersion: 2,
        target: const WorldInteractTarget(x: 1.5, z: -2.0, yaw: 0.25),
      );
      expect(done.completed, isTrue);
      expect(done.commandId, 'w5-1');
      expect(done.action, 'seat.sit');
      expect(done.objectId, 'furn:seat-1');
      expect(done.state, 'occupied');
      expect(done.objectRevision, 4);
      expect(done.layoutVersion, 2);
      expect(done.claimId, 'claim-1');
      expect(done.landing?.roomId, 'ldk');
      expect(done.landing?.x, 1.5);
      expect(done.landing?.z, -2.0);
      expect(done.landing?.yaw, 0.25);
      expect(done.duplicate, isTrue);
      expect(done.reason, isNull);

      // Exact route and body: slotId is a page-side hint and is NOT sent (PR1's
      // request whitelist has no slotId; the host derives the slot itself).
      expect(requests.single.$1, 'POST');
      expect(
        requests.single.$2,
        Routes.worldInteractions.replaceFirst('{spaceId}', 'alice'),
      );
      expect(requests.single.$3, {
        'commandId': 'w5-1',
        'action': 'seat.sit',
        'objectId': 'furn:seat-1',
        'expectedObjectRevision': 1,
        'layoutVersion': 2,
        'target': {'x': 1.5, 'z': -2.0, 'yaw': 0.25},
      });

      // 409 seat_occupied: parsed as a rejected receipt with host versions.
      final occupied = await api.interact(
        spaceId: 'alice',
        commandId: 'w5-1',
        action: 'seat.sit',
        objectId: 'furn:seat-1',
      );
      expect(occupied.completed, isFalse);
      expect(occupied.reason, 'seat_occupied');
      expect(occupied.objectRevision, 3);
      expect(occupied.layoutVersion, 2);

      // 403 blocked: parsed, not thrown.
      final blocked = await api.interact(
        spaceId: 'alice',
        commandId: 'w5-1',
        action: 'seat.sit',
        objectId: 'furn:seat-1',
      );
      expect(blocked.completed, isFalse);
      expect(blocked.reason, 'blocked');
      expect(blocked.objectRevision, isNull);
      expect(requests, hasLength(3));
      // Absent optional fields are omitted from the body.
      expect(requests[1].$3, {
        'commandId': 'w5-1',
        'action': 'seat.sit',
        'objectId': 'furn:seat-1',
      });
    });

    test('interact validation rejects bad input before any request', () async {
      var calls = 0;
      server.listen((r) async {
        calls += 1;
        await r.drain<void>();
        await r.response.close();
      });
      final bad = <Future<Object?> Function()>[
        () => api.interact(
          spaceId: 'alice',
          commandId: 'w5-1',
          action: 'jump',
          objectId: 'furn:seat-1',
        ),
        () => api.interact(
          spaceId: 'alice',
          commandId: 'w5-1',
          action: 'seat.sit',
          objectId: 'bad object',
        ),
        () => api.interact(
          spaceId: 'alice',
          commandId: '',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
        ),
        () => api.interact(
          spaceId: 'alice',
          commandId: 'w5-1',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          slotId: 'bad slot',
        ),
        () => api.interact(
          spaceId: 'alice',
          commandId: 'w5-1',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          expectedObjectRevision: -1,
        ),
        () => api.interact(
          spaceId: 'alice',
          commandId: 'w5-1',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          layoutVersion: -1,
        ),
      ];
      for (final call in bad) {
        await expectLater(call(), throwsFormatException);
      }
      expect(calls, 0);
    });

    test('interact heartbeat renews claims and maps 409 claim_expired', () async {
      final bodies = <Map<String, Object?>?>[];
      server.listen((r) async {
        final raw = await utf8.decoder.bind(r).join();
        bodies.add(raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>);
        if (bodies.length == 1) {
          r.response.write(
            jsonEncode({
              'claims': [
                {
                  'claimId': 'claim-1',
                  'objectId': 'furn:seat-1',
                  'leaseExpiresAt': '2026-12-20T12:00:00.000Z',
                  'objectRevision': 4,
                },
              ],
              'layoutVersion': 2,
            }),
          );
        } else {
          r.response.statusCode = 409;
          r.response.write(
            jsonEncode({
              'error': 'conflict',
              'reason': 'claim_expired',
              'layoutVersion': 2,
            }),
          );
        }
        await r.response.close();
      });

      final renewed = await api.interactHeartbeat(
        spaceId: 'alice',
        claimIds: const ['claim-1'],
      );
      expect(renewed.expired, isFalse);
      expect(renewed.layoutVersion, 2);
      expect(renewed.claims.single.claimId, 'claim-1');
      expect(renewed.claims.single.objectId, 'furn:seat-1');
      expect(renewed.claims.single.objectRevision, 4);
      expect(
        renewed.claims.single.leaseExpiresAt,
        DateTime.utc(2026, 12, 20, 12),
      );
      expect(bodies.single, {
        'claimIds': ['claim-1'],
      });

      final expired = await api.interactHeartbeat(spaceId: 'alice');
      expect(expired.expired, isTrue);
      expect(expired.claims, isEmpty);
      expect(expired.layoutVersion, 2);
      expect(bodies[1], <String, Object?>{});
    });

    test('interact heartbeat validates claim ids and paths locally', () async {
      var calls = 0;
      server.listen((r) async {
        calls += 1;
        await r.drain<void>();
        await r.response.close();
      });
      await expectLater(
        api.interactHeartbeat(spaceId: 'alice', claimIds: const []),
        throwsFormatException,
      );
      await expectLater(
        api.interactHeartbeat(
          spaceId: 'alice',
          claimIds: [for (var i = 0; i < 17; i++) 'c$i'],
        ),
        throwsFormatException,
      );
      await expectLater(
        api.interactHeartbeat(spaceId: 'alice', claimIds: const ['']),
        throwsFormatException,
      );
      expect(calls, 0);
    });

    test('recovery GETs /recovery and parses self, ended visits and journeys', () async {
      final requests = <(String, String)>[];
      server.listen((r) async {
        requests.add((r.method, r.uri.path));
        r.response.write(
          jsonEncode({
            'spaceId': 'bob',
            'epoch': 'ep-1',
            'generation': 3,
            'recoveredAt': '2026-12-20T12:00:00.000Z',
            'restarted': true,
            'self': {
              'residentId': 'alice',
              'spaceId': 'bob',
              'x': 10.5,
              'y': 0,
              'z': -6.0,
              'roomId': 'foyer',
              'cellId': 'foyer',
              'location': 'indoor',
              'motion': 'idle',
            },
            'endedVisitIds': ['visit-1'],
            'journeys': [
              {'journeyId': 'j1', 'status': 'arrived'},
              {
                'journeyId': 'j2',
                'status': 'returning',
                'destinationRoomId': 'ldk',
              },
            ],
            'layoutVersion': 2,
          }),
        );
        await r.response.close();
      });

      final snapshot = await api.recovery('bob');
      expect(snapshot.spaceId, 'bob');
      expect(snapshot.epoch, 'ep-1');
      expect(snapshot.generation, 3);
      expect(snapshot.recoveredAt, DateTime.utc(2026, 12, 20, 12));
      expect(snapshot.restarted, isTrue);
      expect(snapshot.self.residentId, 'alice');
      expect(snapshot.self.spaceId, 'bob');
      expect(snapshot.self.x, 10.5);
      expect(snapshot.self.z, -6.0);
      expect(snapshot.self.roomId, 'foyer');
      expect(snapshot.self.cellId, 'foyer');
      expect(snapshot.self.location, 'indoor');
      expect(snapshot.self.toSafePoint().x, 10.5);
      expect(snapshot.endedVisitIds, ['visit-1']);
      expect(snapshot.journeys.map((j) => j.journeyId).toList(), ['j1', 'j2']);
      expect(snapshot.journeys.last.destinationRoomId, 'ldk');
      expect(snapshot.layoutVersion, 2);
      expect(requests.single.$1, 'GET');
      expect(
        requests.single.$2,
        Routes.worldSpaceRecovery.replaceFirst('{spaceId}', 'bob'),
      );
    });

    test('recovery rejects malformed shapes', () async {
      server.listen((r) async {
        await r.drain<void>();
        r.response.write(jsonEncode({'spaceId': 'bob', 'epoch': 'ep'}));
        await r.response.close();
      });
      await expectLater(api.recovery('bob'), throwsFormatException);
    });

    test('interactDoor supports locked and keeps 403 denial semantics', () async {
      final bodies = <Map<String, Object?>?>[];
      server.listen((r) async {
        final raw = await utf8.decoder.bind(r).join();
        bodies.add(raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>);
        if (bodies.length == 1) {
          r.response.write(
            jsonEncode({
              'doorState': {
                'doorId': 'front',
                'state': 'locked',
                'revision': 7,
              },
            }),
          );
        } else {
          r.response.statusCode = 403;
          r.response.write(
            jsonEncode({
              'error': 'door_locked',
              'doorState': {'doorId': 'front', 'state': 'locked'},
              'reason': 'forbidden',
            }),
          );
        }
        await r.response.close();
      });

      final locked = await api.interactDoor(
        spaceId: 'alice',
        doorId: 'front',
        locked: true,
        expectedRevision: 6,
        commandId: 'door-1',
      );
      expect(locked.state, 'locked');
      expect(locked.revision, 7);
      expect(bodies.single, {
        'locked': true,
        'expectedRevision': 6,
        'commandId': 'door-1',
      });

      final denied = await api.interactDoor(
        spaceId: 'alice',
        doorId: 'front',
        locked: true,
      );
      expect(denied.state, 'locked');
      expect(denied.revision, 0);
      expect(denied.reason, 'forbidden');

      // open and locked are mutually exclusive locally.
      await expectLater(
        api.interactDoor(spaceId: 'alice', doorId: 'front', open: true, locked: true),
        throwsFormatException,
      );
      expect(bodies, hasLength(2));
    });

    test('enterHome parses additive objects, layoutVersion and generation', () async {
      server.listen((r) async {
        await r.drain<void>();
        r.response.write(
          jsonEncode({
            ..._homeEntry(),
            'epoch': 'ep-1',
            'seq': 3,
            'tServer': 1000,
            'frozen': false,
            'objects': [
              {
                'objectId': 'light:living:ceiling',
                'kind': 'light',
                'roomId': 'living',
                'revision': 0,
                'state': 'on',
              },
              {
                'objectId': 'furn:seat-1',
                'kind': 'seat',
                'roomId': 'living',
                'revision': 2,
                'state': 'occupied',
                'occupiedBySelf': true,
              },
              {
                'objectId': 'furn:item-1',
                'kind': 'item',
                'roomId': 'living',
                'revision': 1,
                'state': 'placed',
                'x': 1.5,
                'z': -2.0,
                'yaw': 0.5,
              },
            ],
            'layoutVersion': 2,
            'generation': 3,
          }),
        );
        await r.response.close();
      });
      final entry = await api.enterHome(spaceId: 'alice');
      expect(entry.objects, hasLength(3));
      expect(entry.objects[1].occupiedBySelf, isTrue);
      expect(entry.objects[2].x, 1.5);
      expect(entry.layoutVersion, 2);
      expect(entry.generation, 3);
    });

    test('enterHome rejects malformed additive objects/versions', () async {
      var mode = 0;
      server.listen((r) async {
        mode += 1;
        await r.drain<void>();
        r.response.write(
          jsonEncode({
            ..._homeEntry(),
            if (mode == 1)
              'objects': [
                {'objectId': 'bad object', 'kind': 'light'},
              ]
            else
              'generation': -1,
          }),
        );
        await r.response.close();
      });
      await expectLater(api.enterHome(spaceId: 'alice'), throwsFormatException);
      await expectLater(api.enterHome(spaceId: 'alice'), throwsFormatException);
    });
  });

  group('R3/W5 DTO strictness', () {
    test('WorldSnapshot reads objects/generation and rejects revoked objects', () {
      final snap = WorldSnapshot.fromJson({
        'spaceId': 'alice',
        'epoch': 'ep-1',
        'seq': 8,
        'tServer': 1300,
        'full': true,
        'home': true,
        'residents': <Object?>[],
        'objects': [
          {
            'objectId': 'light:ldk:ceiling',
            'kind': 'light',
            'roomId': 'ldk',
            'revision': 1,
            'state': 'on',
          },
          {
            'objectId': 'furn:seat-1',
            'kind': 'seat',
            'roomId': 'ldk',
            'revision': 2,
            'state': 'occupied',
            'occupiedBySelf': true,
          },
        ],
        'generation': 4,
      });
      expect(snap.hasObjects, isTrue);
      expect(snap.generation, 4);
      expect(snap.objects, hasLength(2));
      expect(snap.objects.last.occupiedBySelf, isTrue);

      // Old host frame: no objects key → hasObjects false, generation null.
      final legacy = WorldSnapshot.fromJson({
        'spaceId': 'alice',
        'epoch': 'ep-1',
        'seq': 9,
        'tServer': 1301,
        'residents': <Object?>[],
      });
      expect(legacy.hasObjects, isFalse);
      expect(legacy.objects, isEmpty);
      expect(legacy.generation, isNull);

      final base = <String, Object?>{
        'spaceId': 'alice',
        'epoch': 'ep-1',
        'seq': 10,
        'tServer': 1302,
        'full': true,
        'residents': <Object?>[],
      };
      // Revoked frames must not carry objects.
      expect(
        () => WorldSnapshot.fromJson({
          ...base,
          'revoked': true,
          'reason': 'blocked',
          'objects': <Object?>[],
        }),
        throwsFormatException,
      );
      // Unknown object keys / bad state / bad revision / flag mismatch rejected.
      for (final object in <Map<String, Object?>>[
        {
          'objectId': 'light:ldk:ceiling',
          'kind': 'light',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'on',
          'extra': 1,
        },
        {
          'objectId': 'light:ldk:ceiling',
          'kind': 'light',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'occupied',
        },
        {
          'objectId': 'furn:seat-1',
          'kind': 'seat',
          'roomId': 'ldk',
          'revision': -1,
          'state': 'available',
        },
        {
          'objectId': 'furn:seat-1',
          'kind': 'seat',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'available',
          'occupiedBySelf': true,
        },
        {
          'objectId': 'light:ldk:ceiling',
          'kind': 'light',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'on',
          'x': 1,
        },
        {
          'objectId': 'furn:item-1',
          'kind': 'item',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'placed',
          'x': 1,
        },
      ]) {
        expect(
          () => WorldSnapshot.fromJson({
            ...base,
            'objects': [object],
          }),
          throwsFormatException,
          reason: '$object',
        );
      }
      expect(
        () => WorldSnapshot.fromJson({...base, 'generation': -1}),
        throwsFormatException,
      );
      expect(
        () => WorldSnapshot.fromJson({
          ...base,
          'objects': [
            for (var i = 0; i < 97; i++)
              {
                'objectId': 'furn:item-$i',
                'kind': 'item',
                'roomId': 'ldk',
                'revision': 0,
                'state': 'placed',
              },
          ],
        }),
        throwsFormatException,
      );
    });
  });

  group('R3/W5 可搬座椅 held/available 口径与 slotId', () {
    test('座位对象允许 held（拿起）并携带 slotId', () {
      final heldSeat = WorldObjectState.fromJson({
        'objectId': 'furn:modern_arm_chair_01',
        'kind': 'seat',
        'roomId': 'ldk',
        'revision': 4,
        'state': 'held',
        'heldBySelf': true,
        'slotId': '@carry',
        'x': 1.5,
        'z': -2.0,
        'yaw': 0.5,
      });
      expect(heldSeat.kind, 'seat');
      expect(heldSeat.state, 'held');
      expect(heldSeat.heldBySelf, isTrue);
      expect(heldSeat.slotId, '@carry');
      expect(heldSeat.toJson()['slotId'], '@carry');

      // 放下后座椅回到 available。
      final placed = WorldObjectState.fromJson({
        'objectId': 'furn:modern_arm_chair_01',
        'kind': 'seat',
        'roomId': 'ldk',
        'revision': 5,
        'state': 'available',
        'slotId': '0',
      });
      expect(placed.state, 'available');
      expect(placed.slotId, '0');
      // 物件仍是 placed|held，灯仍是 on|off；非法 slotId 拒绝。
      expect(
        () => WorldObjectState.fromJson({
          'objectId': 'furn:item-1',
          'kind': 'item',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'available',
        }),
        throwsFormatException,
      );
      expect(
        () => WorldObjectState.fromJson({
          'objectId': 'furn:modern_arm_chair_01',
          'kind': 'seat',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'available',
          'slotId': 'bad slot',
        }),
        throwsFormatException,
      );
      // heldBySelf 只与 held 配对；座位 held 时不得带 occupiedBySelf。
      expect(
        () => WorldObjectState.fromJson({
          'objectId': 'furn:modern_arm_chair_01',
          'kind': 'seat',
          'roomId': 'ldk',
          'revision': 0,
          'state': 'held',
          'occupiedBySelf': true,
        }),
        throwsFormatException,
      );
    });

    test('snapshot/enterHome 接受 held 座椅与 slotId，不整帧拒绝', () {
      final snap = WorldSnapshot.fromJson({
        'spaceId': 'alice',
        'epoch': 'ep-1',
        'seq': 3,
        'tServer': 1000,
        'full': true,
        'home': true,
        'residents': <Object?>[],
        'objects': [
          {
            'objectId': 'furn:modern_arm_chair_01',
            'kind': 'seat',
            'roomId': 'ldk',
            'revision': 4,
            'state': 'held',
            'heldBySelf': true,
            'slotId': '@carry',
          },
        ],
        'generation': 2,
      });
      expect(snap.objects.single.state, 'held');
      expect(snap.objects.single.slotId, '@carry');

      final entry = WorldHomeEntry.fromJson({
        ..._homeEntry(),
        'objects': [
          {
            'objectId': 'furn:modern_arm_chair_01',
            'kind': 'seat',
            'roomId': 'living',
            'revision': 4,
            'state': 'held',
            'slotId': '@carry',
          },
        ],
        'layoutVersion': 2,
        'generation': 3,
      });
      expect(entry.objects.single.state, 'held');
      expect(entry.layoutVersion, 2);
      expect(entry.generation, 3);
    });

    test('item.pick/place 回执按宿主口径解析（held / available）', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final connection = HostConnection(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'fixture',
      );
      final api = WorldApi(connection);
      final bodies = <Map<String, Object?>?>[];
      server.listen((r) async {
        final raw = await utf8.decoder.bind(r).join();
        bodies.add(raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>);
        final pick = bodies.length == 1;
        r.response.write(
          jsonEncode({
            'commandId': 'w5-1',
            'action': pick ? 'item.pick' : 'item.place',
            'objectId': 'furn:modern_arm_chair_01',
            'objectRevision': pick ? 4 : 5,
            'state': pick ? 'held' : 'available',
            'phase': 'completed',
            if (pick) 'claimId': 'claim-carry-1',
            if (!pick)
              'landing': {'roomId': 'ldk', 'x': 1.5, 'z': -2.0, 'yaw': 0.5},
            'layoutVersion': 2,
          }),
        );
        await r.response.close();
      });
      addTearDown(() async {
        await connection.close();
        await server.close(force: true);
      });

      final picked = await api.interact(
        spaceId: 'alice',
        commandId: 'w5-1',
        action: 'item.pick',
        objectId: 'furn:modern_arm_chair_01',
        slotId: '@carry',
      );
      expect(picked.completed, isTrue);
      expect(picked.state, 'held');
      expect(picked.claimId, 'claim-carry-1');
      // slotId 默认不上送（PR1 请求体白名单不含）。
      expect(bodies.single, {
        'commandId': 'w5-1',
        'action': 'item.pick',
        'objectId': 'furn:modern_arm_chair_01',
      });

      final placed = await api.interact(
        spaceId: 'alice',
        commandId: 'w5-2',
        action: 'item.place',
        objectId: 'furn:modern_arm_chair_01',
        slotId: '@carry',
        target: const WorldInteractTarget(x: 1.5, z: -2.0, yaw: 0.5),
        sendSlotId: true,
      );
      expect(placed.completed, isTrue);
      expect(placed.state, 'available');
      expect(placed.landing?.roomId, 'ldk');
      // 显式开启后 slotId 原样上送。
      expect(bodies[1], {
        'commandId': 'w5-2',
        'action': 'item.place',
        'objectId': 'furn:modern_arm_chair_01',
        'slotId': '@carry',
        'target': {'x': 1.5, 'z': -2.0, 'yaw': 0.5},
      });
    });
  });
}
