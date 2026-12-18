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
}
