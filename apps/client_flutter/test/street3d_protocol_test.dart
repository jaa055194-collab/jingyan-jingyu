import 'dart:convert';

import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';

final _clock = DateTime.utc(2026, 11, 26, 8);

WorldSpaceLayout _layout(
  String id, {
  int rooms = 1,
  int furniture = 1,
  String? mainColor = '#4F8FBF',
}) => WorldSpaceLayout.fromJson({
  'spaceId': id,
  'version': 3,
  'style': 'seaside',
  'mainColor': mainColor,
  'rooms': [
    for (var r = 0; r < rooms; r++)
      {
        'roomId': 'room$r',
        'name': '房间$r',
        'furniture': [
          for (var f = 0; f < furniture; f++)
            {
              'itemId': 'item$f',
              'assetId': 'asset_$f',
              'x': 1,
              'y': 0,
              'z': 2,
              'rotation': 0.5,
            },
        ],
      },
  ],
  'updatedAt': '2026-11-25T08:00:00.000Z',
});

WorldPresenceRecord _record(
  String id, {
  String spaceId = 'alice',
  String updatedAt = '2026-11-25T08:00:01.000Z',
}) => WorldPresenceRecord.fromJson({
  'residentId': id,
  'spaceId': spaceId,
  'position': {'x': 1.5, 'y': 0, 'z': -3},
  'motion': 'walk',
  'updatedAt': updatedAt,
});

Map<String, Object?> _decode(String json) =>
    jsonDecode(json) as Map<String, Object?>;

String _page(String type, Object? payload, {Object? v = 1}) =>
    jsonEncode({'v': v, 'type': type, 'ts': 1764115200000, 'payload': payload});

Street3DPageMessage _parse(String type, Object? payload) =>
    Street3DPageMessage.parse(_page(type, payload));

void main() {
  group('ids and labels', () {
    test('ids follow the page pattern', () {
      expect(isStreet3DId('alice'), isTrue);
      expect(isStreet3DId('A-b_9'), isTrue);
      expect(isStreet3DId('a' * 64), isTrue);
      expect(isStreet3DId('a' * 65), isFalse);
      expect(isStreet3DId(''), isFalse);
      expect(isStreet3DId('a b'), isFalse);
      expect(isStreet3DId('鲸'), isFalse);
    });

    test('labels are trimmed and cut to 32 characters', () {
      expect(street3dLabel('  我的别墅 '), '我的别墅');
      expect(street3dLabel('   '), isNull);
      expect(street3dLabel(null), isNull);
      expect(street3dLabel('鲸' * 40), '鲸' * 32);
      expect(street3dLabel('😀' * 33), '😀' * 32);
    });

    test('relations and roles use the wire names', () {
      expect(
        [for (final r in Street3DRelation.values) r.wire],
        ['self', 'own_ai', 'friend', 'other'],
      );
      expect(
        [for (final r in Street3DRole.values) r.wire],
        ['self', 'own_ai', 'friend', 'visitor', 'other'],
      );
    });
  });

  group('host messages', () {
    test('hello-ack carries the config, clamped to the protocol ranges', () {
      final host = Street3DHostMessages(clock: () => _clock);
      expect(_decode(host.helloAck()), {
        'v': 1,
        'type': 'hello-ack',
        'id': 'h-1',
        'ts': _clock.millisecondsSinceEpoch,
        'payload': {
          'v': '1.9',
          'config': {
            'theme': 'light',
            'quality': 'high',
            'maxResidents': 8,
            'statsIntervalMs': 0,
            'adaptiveResolution': false,
            'interactions': false,
          },
        },
      });
      final clamped = _decode(
        host.helloAck(
          theme: 'dark',
          quality: 'low',
          maxResidents: 20,
          statsIntervalMs: 300,
        ),
      );
      expect(clamped['id'], 'h-2');
      expect((clamped['payload'] as Map)['config'], {
        'theme': 'dark',
        'quality': 'low',
        'maxResidents': 8,
        'statsIntervalMs': 1000,
        'adaptiveResolution': false,
        'interactions': false,
      });
      final fallback = _decode(
        host.helloAck(theme: 'sepia', quality: 'ultra', maxResidents: 0),
      );
      expect((fallback['payload'] as Map)['config'], {
        'theme': 'light',
        'quality': 'high',
        'maxResidents': 1,
        'statsIntervalMs': 0,
        'adaptiveResolution': false,
        'interactions': false,
      });
    });

    test('W6 hello-ack: mid tier, explicit fixed resolution and capture mode', () {
      final host = Street3DHostMessages(clock: () => _clock);
      // W6 host policy: explicit tier + adaptiveResolution:false + stats 1000.
      final mid = _decode(
        host.helloAck(quality: 'mid', statsIntervalMs: 1000, walk: true),
      );
      expect((mid['payload'] as Map)['config'], {
        'theme': 'light',
        'quality': 'mid',
        'maxResidents': 8,
        'statsIntervalMs': 1000,
        'adaptiveResolution': false,
        'interactions': false,
        'walk': true,
      });
      // Old hosts that omit the flag keep the page's old default: the flag is
      // always written so a W6 host never silently enters the adaptive ladder.
      final adaptive = _decode(
        host.helloAck(quality: 'mid', adaptiveResolution: true),
      );
      expect(
        ((adaptive['payload'] as Map)['config'] as Map)['adaptiveResolution'],
        isTrue,
      );
      expect(
        ((_decode(host.helloAck(quality: 'mid'))['payload'] as Map)['config']
            as Map)['quality'],
        'mid',
      );
      // statsIntervalMs below 1000 clamps up to 1000; 0 stays 0.
      expect(
        ((_decode(host.helloAck(statsIntervalMs: 1))['payload'] as Map)['config']
            as Map)['statsIntervalMs'],
        1000,
      );
      expect(
        ((_decode(host.helloAck(statsIntervalMs: 0))['payload'] as Map)['config']
            as Map)['statsIntervalMs'],
        0,
      );
    });

    test('a space is its host layout plus the street fields', () {
      final space = Street3DSpace(
        layout: _layout('alice'),
        slot: 0,
        label: ' 我的别墅 ',
        relation: Street3DRelation.self,
      );
      expect(space.toJson(), {
        'spaceId': 'alice',
        'version': 3,
        'style': 'seaside',
        'mainColor': '#4F8FBF',
        'rooms': [
          {
            'roomId': 'room0',
            'name': '房间0',
            'furniture': [
              {
                'itemId': 'item0',
                'assetId': 'asset_0',
                'x': 1.0,
                'y': 0.0,
                'z': 2.0,
                'rotation': 0.5,
              },
            ],
          },
        ],
        'updatedAt': '2026-11-25T08:00:00.000Z',
        'slot': 0,
        'label': '我的别墅',
        'relation': 'self',
      });
      final bare = Street3DSpace(
        layout: _layout('bob', mainColor: null),
        slot: 12,
        label: '  ',
      ).toJson();
      expect(bare.containsKey('slot'), isFalse);
      expect(bare.containsKey('label'), isFalse);
      expect(bare['mainColor'], isNull);
      expect(bare['relation'], 'other');
    });

    test('layout keeps the first 12 spaces with valid, unrepeated ids', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final message = _decode(
        host.layout([
          Street3DSpace(layout: _layout('bad id')),
          for (var i = 0; i < 14; i++) Street3DSpace(layout: _layout('s$i')),
          Street3DSpace(layout: _layout('s0')),
        ]),
      );
      expect(message['type'], 'layout');
      final sent = (message['payload'] as Map)['spaces'] as List;
      expect(
        [for (final s in sent) (s as Map)['spaceId']],
        [for (var i = 0; i < 12; i++) 's$i'],
      );
    });

    test('a layout over 256 KiB is sent without furniture', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final spaces = [
        for (var i = 0; i < 12; i++)
          Street3DSpace(layout: _layout('s$i', rooms: 4, furniture: 100)),
      ];
      final full = jsonEncode([for (final s in spaces) s.toJson()]);
      expect(utf8.encode(full).length, greaterThan(street3dMaxMessageBytes));
      final json = host.layout(spaces);
      expect(
        utf8.encode(json).length,
        lessThanOrEqualTo(street3dMaxMessageBytes),
      );
      final sent = (_decode(json)['payload'] as Map)['spaces'] as List;
      expect(sent, hasLength(12));
      final rooms = (sent.first as Map)['rooms'] as List;
      expect(rooms, hasLength(4));
      expect((rooms.first as Map)['name'], '房间0');
      expect((rooms.first as Map)['furniture'], isEmpty);
    });

    test('presence sends each resident with valid ids once', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final one = _decode(
        host.presence(42, [
          Street3DResident(
            record: _record('ai1'),
            label: '小鲸',
            role: Street3DRole.ownAi,
          ),
        ]),
      );
      expect(one['type'], 'presence');
      expect(one['payload'], {
        't': 42,
        'residents': [
          {
            'residentId': 'ai1',
            'spaceId': 'alice',
            'x': 1.5,
            'y': 0.0,
            'z': -3.0,
            'motion': 'walk',
            'updatedAt': '2026-11-25T08:00:01.000Z',
            'label': '小鲸',
            'role': 'own_ai',
          },
        ],
      });
      final some = _decode(
        host.presence(43, [
          Street3DResident(record: _record('bad id')),
          Street3DResident(record: _record('r0', spaceId: 'bad space')),
          for (var i = 0; i < 5; i++) Street3DResident(record: _record('r$i')),
          Street3DResident(record: _record('r1')),
        ]),
      );
      final residents = (some['payload'] as Map)['residents'] as List;
      expect(
        [for (final r in residents) (r as Map)['residentId']],
        ['r0', 'r1', 'r2', 'r3', 'r4'],
      );
      expect((residents.first as Map).containsKey('label'), isFalse);
      expect((residents.first as Map)['role'], 'other');
    });

    test(
      'over 32 residents, presence keeps self, own AIs, then the newest',
      () {
        String other(int i) => 'o${i.toString().padLeft(2, '0')}';
        const older = '2026-11-25T07:00:00.000Z';
        final host = Street3DHostMessages(clock: () => _clock);
        final json = _decode(
          host.presence(44, [
            for (var i = 0; i < 40; i++)
              Street3DResident(record: _record(other(i))),
            Street3DResident(
              record: _record('new', updatedAt: '2026-11-25T08:01:00.000Z'),
            ),
            Street3DResident(
              record: _record('ai1', updatedAt: older),
              role: Street3DRole.ownAi,
            ),
            Street3DResident(
              record: _record('me', updatedAt: older),
              role: Street3DRole.self,
            ),
          ]),
        );
        final residents = (json['payload'] as Map)['residents'] as List;
        // Role first, then the newest; equal times go by residentId.
        expect(
          [for (final r in residents) (r as Map)['residentId']],
          ['me', 'ai1', 'new', for (var i = 0; i < 29; i++) other(i)],
        );
      },
    );

    test('home carries real rooms and furniture but only self and own AI', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final message = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('alice', rooms: 2, furniture: 2),
          residents: [
            Street3DResident(
              record: _record('alice'),
              label: '我',
              role: Street3DRole.self,
            ),
            Street3DResident(
              record: _record('ai1'),
              label: '小鲸',
              role: Street3DRole.ownAi,
            ),
            Street3DResident(
              record: _record('bob'),
              label: '阿青',
              role: Street3DRole.friend,
            ),
            Street3DResident(
              record: _record('ai2', spaceId: 'bob'),
              role: Street3DRole.ownAi,
            ),
          ],
          localDefault: true,
          roomId: 'room1',
        ),
      );

      expect(message['type'], 'home');
      final payload = message['payload'] as Map<String, Object?>;
      expect(payload['localDefault'], isTrue);
      expect(payload['roomId'], 'room1');
      // No doors supplied: the pre-1.7 payload shape is unchanged (additive key).
      expect(payload.containsKey('doors'), isFalse);
      final space = payload['space'] as Map<String, Object?>;
      expect(space['spaceId'], 'alice');
      expect(space['relation'], 'self');
      final rooms = space['rooms'] as List;
      expect(rooms, hasLength(2));
      final furniture = (rooms.first as Map)['furniture'] as List;
      expect(furniture, hasLength(2));
      expect((furniture.first as Map)['assetId'], 'asset_0');
      expect(
        [
          for (final resident in payload['residents'] as List)
            (resident as Map)['residentId'],
        ],
        ['alice', 'ai1'],
      );
      expect(jsonEncode(payload), isNot(contains('阿青')));

      expect(_decode(host.homeRoom('room1'))['payload'], {'roomId': 'room1'});
      expect(_decode(host.homeExit())['type'], 'home-exit');
      expect(
        () => host.home(
          selfId: 'alice',
          layout: _layout('bob'),
          residents: const [],
        ),
        throwsArgumentError,
      );
    });

    test(
      'home accepts host-valid Unicode IDs and rejects no renderable room',
      () {
        final host = Street3DHostMessages(clock: () => _clock);
        final layout = WorldSpaceLayout(
          spaceId: 'alice',
          version: 1,
          style: 'modern',
          mainColor: null,
          rooms: const [
            WorldRoomLayout(
              roomId: '客厅 一',
              name: '客厅',
              furniture: [
                WorldFurniturePlacement(
                  itemId: '沙发-一',
                  assetId: 'asset:sofa',
                  x: 0,
                  y: 0,
                  z: 0,
                  rotation: 0,
                ),
              ],
            ),
          ],
          updatedAt: _clock,
        );
        final payload =
            _decode(
                  host.home(
                    selfId: 'alice',
                    layout: layout,
                    residents: const [],
                    roomId: '客厅 一',
                  ),
                )['payload']
                as Map<String, Object?>;
        expect((payload['roomId']), '客厅 一');
        final rooms = (payload['space'] as Map)['rooms'] as List;
        expect(((rooms.single as Map)['roomId']), '客厅 一');
        expect(
          (((rooms.single as Map)['furniture'] as List).single
              as Map)['itemId'],
          '沙发-一',
        );
        expect(_decode(host.homeRoom('客厅 一'))['payload'], {'roomId': '客厅 一'});

        final invalid = WorldSpaceLayout(
          spaceId: 'alice',
          version: 1,
          style: 'modern',
          mainColor: null,
          rooms: const [
            WorldRoomLayout(roomId: 'bad\u0001', name: '坏房间', furniture: []),
          ],
          updatedAt: _clock,
        );
        expect(
          () =>
              host.home(selfId: 'alice', layout: invalid, residents: const []),
          throwsArgumentError,
        );
      },
    );

    test('pause, resume, theme and focus', () {
      final host = Street3DHostMessages(clock: () => _clock);
      Map<String, Object?> body(String json) {
        final m = _decode(json);
        return {'type': m['type'], 'payload': m['payload']};
      }

      expect(body(host.pause()), {'type': 'pause', 'payload': {}});
      expect(body(host.resume()), {'type': 'resume', 'payload': {}});
      expect(body(host.theme('dark')), {
        'type': 'theme',
        'payload': {'mode': 'dark'},
      });
      expect(body(host.theme('sepia')), {
        'type': 'theme',
        'payload': {'mode': 'light'},
      });
      expect(body(host.focusOverview()), {
        'type': 'focus',
        'payload': {'kind': 'overview'},
      });
      expect(body(host.focusVilla('alice')), {
        'type': 'focus',
        'payload': {'kind': 'villa', 'id': 'alice'},
      });
      expect(body(host.focusResident('ai1')), {
        'type': 'focus',
        'payload': {'kind': 'resident', 'id': 'ai1'},
      });
      expect(_decode(host.pause())['id'], 'h-8');
    });
  });

  group('page messages', () {
    test('hello says which protocol the page speaks', () {
      final hello = _parse('hello', {
        'v': '1.0',
        'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
        'limits': {
          'maxSpaces': 12,
          'maxResidents': 8,
          'maxResidentsPerMessage': 32,
        },
        'renderer': {'three': 'r160', 'webgl': 2},
      });
      expect(
        hello,
        isA<Street3DHello>()
            .having((h) => h.version, 'version', '1.0')
            .having((h) => h.webgl, 'webgl', 2)
            .having((h) => h.caps, 'caps', contains('focus'))
            .having((h) => h.compatible, 'compatible', isTrue),
      );
      expect(
        _parse('hello', {'v': '2.0'}),
        isA<Street3DHello>()
            .having((h) => h.compatible, 'compatible', isFalse)
            .having((h) => h.webgl, 'webgl', 0),
      );
    });

    test('ready, tap and camera', () {
      expect(
        _parse('ready', {'restored': true, 'spaces': 3, 'residents': 2}),
        isA<Street3DReady>().having(
          (r) => (r.restored, r.spaces, r.residents),
          'fields',
          (true, 3, 2),
        ),
      );
      expect(
        _parse('tap', {'kind': 'resident', 'id': 'ai1', 'spaceId': 'alice'}),
        isA<Street3DTap>().having((t) => (t.kind, t.id, t.spaceId), 'fields', (
          'resident',
          'ai1',
          'alice',
        )),
      );
      expect(
        _parse('tap', {'kind': 'villa', 'id': 'alice'}),
        isA<Street3DTap>().having((t) => t.spaceId, 'spaceId', isNull),
      );
      expect(
        _parse('camera', {'mode': 'villa', 'spaceId': 'alice'}),
        isA<Street3DCamera>().having((c) => (c.mode, c.spaceId), 'fields', (
          'villa',
          'alice',
        )),
      );
      expect(
        _parse('camera', {'mode': 'overview'}),
        isA<Street3DCamera>().having((c) => c.spaceId, 'spaceId', isNull),
      );
    });

    test('errors and stats', () {
      expect(
        _parse('error', {
          'code': 'bad_payload',
          'message': 'presence.residents[3].x is not a finite number',
          'fatal': false,
          'ref': 'p-42',
        }),
        isA<Street3DPageError>().having(
          (e) => (e.code, e.fatal, e.ref),
          'fields',
          ('bad_payload', false, 'p-42'),
        ),
      );
      // protocol_mismatch and webgl_unavailable are always fatal.
      expect(
        _parse('error', {
          'code': 'protocol_mismatch',
          'message': 'host is 2.0',
          'fatal': false,
        }),
        isA<Street3DPageError>().having((e) => e.fatal, 'fatal', isTrue),
      );
      expect(
        _parse('stats', {
          'fps': 29.5,
          'frameMs': 4.25,
          'calls': 41,
          'mode': 'running',
          'residents': {'shown': 3, 'culled': 1, 'unplaced': 0},
        }),
        isA<Street3DStats>().having(
          (s) => (
            s.fps,
            s.frameMs,
            s.calls,
            s.mode,
            s.shown,
            s.culled,
            s.unplaced,
          ),
          'fields',
          (29.5, 4.25, 41, 'running', 3, 1, 0),
        ),
      );
    });

    test('W6 v1.8 stats blocks parse with bounds and drop bad optional values', () {
      final full = _parse('stats', {
        'fps': 29.9,
        'frameMs': 3.2,
        'calls': 71,
        'mode': 'running',
        'residents': {'shown': 7, 'culled': 3, 'unplaced': 1},
        'pixelRatio': 2,
        'renderScale': 1,
        'heapUsedMb': 48.2,
        'window': {
          'frames': 30,
          'durationMs': 1000,
          'windowSeq': 4,
          'segment': 2,
          'dropped': 1,
          'intervalCount': 3,
          'intervalsUs': [33400, 33100, 34200, -5, 'x', 20000000],
          'fps': 29.789,
          'p50Ms': 33.41,
          'p95Ms': 34.2,
          'p99Ms': 34.2,
          'worstMs': 34.2,
          'meanMs': 33.567,
          'slow1MeanMs': 34.2,
          'low1Fps': null,
          'low1Unavailable': 'sample_below_100',
          'cpuStepMeanMs': 3.2,
          'cpuStepPeakMs': 5.1,
          'callsMean': 71.5,
          'callsPeak': 74,
          'triangles': 4210,
          'geometries': 18,
          'textures': 9,
          'programs': 6,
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
          'pageEpochMs': 0,
        },
        'assets': {
          'mode': 'glb',
          'shellReady': true,
          'currentCellReady': false,
          'loadedCells': 2,
          'doorLeaves': 11,
          'loadedVrm': true,
          'visibleActors': 2,
          'vrmInstances': 2,
        },
        'milestones': {
          'pageReadyMs': 100,
          'homeReceivedMs': 150,
          'shellAttachedMs': 250.4,
          'cellAttachedMs': 300,
          'firstContentSubmitMs': 316,
          'visualConfirmedMs': 333,
          'interactiveReadyMs': 316,
          'unknownKey': 1,
          'bad': -3,
        },
        'actions': {
          'submitted': 3,
          'applied': 2,
          'failed': 1,
          'pending': 1,
          'samples': [
            {'kind': 'door', 'ms': 12.3},
            {'kind': 'bogus', 'ms': 1},
            {'kind': 'input', 'ms': -1},
            {'kind': 'tap', 'ms': 8},
          ],
        },
      });
      expect(full, isA<Street3DStats>());
      final s = full as Street3DStats;
      expect((s.pixelRatio, s.renderScale, s.heapUsedMb), (2.0, 1.0, 48.2));
      final w = s.window!;
      expect((w.frames, w.durationMs, w.windowSeq, w.segment, w.dropped), (30, 1000, 4, 2, 1));
      expect(w.intervalsUs, [33400, 33100, 34200]);
      expect(w.low1Fps, isNull);
      expect(w.low1Unavailable, 'sample_below_100');
      expect(w.cpuStepMeanMs, 3.2);
      expect(w.triangles, 4210);
      final p = s.profile!;
      expect((p.quality, p.profileVersion, p.adaptiveResolution), ('mid', 1, false));
      expect((p.pixelRatio, p.renderScale, p.bufferWidth, p.bufferHeight), (1.5, 1.0, 780, 1688));
      expect((p.antialias, p.shadowMapSize), (true, 2048));
      final a = s.assets!;
      expect((a.mode, a.shellReady, a.currentCellReady, a.loadedCells, a.doorLeaves), ('glb', true, false, 2, 11));
      expect((a.loadedVrm, a.visibleActors, a.vrmInstances), (true, 2, 2));
      expect(s.milestones, {
        'pageReadyMs': 100.0,
        'homeReceivedMs': 150.0,
        'shellAttachedMs': 250.4,
        'cellAttachedMs': 300.0,
        'firstContentSubmitMs': 316.0,
        'visualConfirmedMs': 333.0,
        'interactiveReadyMs': 316.0,
      });
      expect(s.actions!.submitted, 3);
      expect(s.actions!.samples.map((x) => (x.kind, x.ms)), [('door', 12.3), ('tap', 8.0)]);
      expect(s.toWebStatsSample(), {
        'frames': 30,
        'durationMs': 1000,
        'mode': 'running',
        'shown': 7,
        'culled': 3,
      });
      // Old pages (no v1.8 blocks) still parse; unknown quality falls back to high.
      final old = _parse('stats', {
        'fps': 30,
        'frameMs': 1,
        'calls': 2,
        'mode': 'idle',
        'residents': {'shown': 0, 'culled': 0, 'unplaced': 0},
      }) as Street3DStats;
      expect((old.window, old.profile, old.assets, old.actions), (null, null, null, null));
      expect(old.milestones, isEmpty);
      expect(old.toWebStatsSample(), isNull);
      final badOptional = _parse('stats', {
        'fps': 30,
        'frameMs': 1,
        'calls': 2,
        'mode': 'running',
        'residents': {'shown': 1, 'culled': 0, 'unplaced': 0},
        'pixelRatio': 'x',
        'heapUsedMb': -1,
        'window': 'bad',
        'profile': {'quality': 'ultra'},
        'assets': {'mode': 'x'},
        'milestones': 'bad',
        'actions': {'samples': 'bad'},
      }) as Street3DStats;
      expect((badOptional.pixelRatio, badOptional.heapUsedMb), (null, null));
      expect(badOptional.window!.frames, 0);
      expect(badOptional.profile!.quality, 'high');
      expect(badOptional.assets!.mode, 'none');
      expect(badOptional.milestones, isEmpty);
      expect(badOptional.actions!.samples, isEmpty);
    });

    test('a missing or null payload is read as {}, as PROTOCOL.md says', () {
      for (final raw in [
        jsonEncode({'v': 1, 'type': 'ready'}),
        jsonEncode({'v': 1, 'type': 'ready', 'payload': null}),
      ]) {
        final message = Street3DPageMessage.parse(raw);
        expect(message, isA<Street3DInvalidMessage>(), reason: raw);
        expect(
          (message as Street3DInvalidMessage).reason,
          'ready.restored is invalid',
          reason: raw,
        );
      }
    });

    test('anything malformed, unknown or oversized is invalid', () {
      final raws = [
        'not json',
        '[]',
        '"hello"',
        jsonEncode({'v': 2, 'type': 'ready', 'payload': {}}),
        jsonEncode({'v': 1, 'payload': {}}),
        jsonEncode({'v': 1, 'type': 'ready', 'payload': []}),
        _page('teleport', {}),
        _page('hello', {'v': 1}),
        _page('ready', {'restored': 'yes', 'spaces': 1, 'residents': 0}),
        _page('tap', {'kind': 'ground', 'id': 'alice'}),
        _page('tap', {'kind': 'villa', 'id': 'bad id'}),
        _page('camera', {'mode': 'free'}),
        _page('error', {'code': 'internal'}),
        _page('stats', {
          'fps': 30,
          'frameMs': 1,
          'calls': -1,
          'mode': 'idle',
          'residents': {'shown': 0, 'culled': 0, 'unplaced': 0},
        }),
      ];
      for (final raw in raws) {
        expect(
          Street3DPageMessage.parse(raw),
          isA<Street3DInvalidMessage>(),
          reason: raw,
        );
      }
      final big = _page('error', {
        'code': 'internal',
        'message': 'x' * (street3dMaxMessageBytes + 1),
        'fatal': false,
      });
      expect(
        Street3DPageMessage.parse(big),
        isA<Street3DInvalidMessage>().having(
          (m) => m.reason,
          'reason',
          contains('256 KiB'),
        ),
      );
    });
  });

  group('v1.4 local player', () {
    test('hello-ack only sets walk when enabled', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final off = _decode(host.helloAck())['payload'] as Map;
      expect(((off['config'] as Map)).containsKey('walk'), isFalse);
      final on = _decode(host.helloAck(walk: true))['payload'] as Map;
      expect((on['config'] as Map)['walk'], true);
    });

    test('player carries the authoritative street position', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final envelope = _decode(
        host.player(seq: 9, x: 16.5, z: -3.25, yaw: 1.57),
      );
      expect(envelope, {
        'v': 1,
        'type': 'player',
        'id': 'h-1',
        'ts': _clock.millisecondsSinceEpoch,
        'payload': {'seq': 9, 'x': 16.5, 'z': -3.25, 'yaw': 1.57},
      });
      final withoutYaw =
          (_decode(host.player(seq: 0, x: 0, z: 0))['payload'] as Map)
              .containsKey('yaw');
      expect(withoutYaw, isFalse);
      expect(() => host.player(seq: -1, x: 0, z: 0), throwsFormatException);
      expect(
        () => host.player(seq: 1, x: double.nan, z: 0),
        throwsFormatException,
      );
    });

    test('input parses a bounded move intent and optional prediction', () {
      final parsed = Street3DPageMessage.parse(
        _page('input', {
          'seq': 12,
          'move': {'x': 0.2, 'z': -0.4},
          'pos': {'x': 3.1, 'z': 4.2},
          'unknown': 'ignored',
        }),
      );
      expect(parsed, isA<Street3DInput>());
      final input = parsed as Street3DInput;
      expect(input.seq, 12);
      expect(input.dx, 0.2);
      expect(input.dz, -0.4);
      expect(input.posX, 3.1);
      expect(input.posZ, 4.2);
      expect(input.isStill, isFalse);
      final still = Street3DPageMessage.parse(
        _page('input', {
          'seq': 13,
          'move': {'x': 0.0, 'z': 0.0},
        }),
      ) as Street3DInput;
      expect(still.isStill, isTrue);
    });

    test('input rejects bad payloads and oversized vectors', () {
      final raws = [
        _page('input', {}),
        _page('input', {
          'seq': -1,
          'move': {'x': 0, 'z': 0},
        }),
        _page('input', {
          'seq': 1.5,
          'move': {'x': 0, 'z': 0},
        }),
        _page('input', {'seq': 1}),
        _page('input', {
          'seq': 1,
          'move': {'x': 'left', 'z': 0},
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 2, 'z': 0},
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 0.5, 'z': 0.5},
          'pos': {'x': 0},
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 0.5, 'z': 0.5},
          'pos': 'here',
        }),
      ];
      for (final raw in raws) {
        expect(
          Street3DPageMessage.parse(raw),
          isA<Street3DInvalidMessage>(),
          reason: raw,
        );
      }
    });
  });

  group('v1.6 door messages', () {
    test('door-state encodes open/closed/locked with bounded reason', () {
      final host = Street3DHostMessages(clock: () => _clock);
      expect(_decode(host.doorState(doorId: 'front', state: 'open')), {
        'v': 1,
        'type': 'door-state',
        'id': 'h-1',
        'ts': _clock.millisecondsSinceEpoch,
        'payload': {'doorId': 'front', 'state': 'open'},
      });
      final locked = _decode(
        host.doorState(
          doorId: 'front',
          state: 'locked',
          reason: 'indoor_requires_invitation',
        ),
      );
      expect(
        (locked['payload'] as Map)['reason'],
        'indoor_requires_invitation',
      );
      expect(
        () => host.doorState(doorId: 'front', state: 'broken'),
        throwsArgumentError,
      );
      expect(
        () =>
            host.doorState(doorId: 'front', state: 'locked', reason: 'x' * 121),
        throwsArgumentError,
      );
    });

    test('enter-home defaults to front and accepts optional space', () {
      final first = Street3DPageMessage.parse(_page('enter-home', {}));
      expect(first, isA<Street3DEnterHome>());
      expect((first as Street3DEnterHome).doorId, 'front');
      expect(first.spaceId, isNull);
      final withSpace = Street3DPageMessage.parse(
        _page('enter-home', {'spaceId': 'alice', 'doorId': 'front'}),
      ) as Street3DEnterHome;
      expect(withSpace.spaceId, 'alice');
      expect(withSpace.doorId, 'front');
    });

    test('door-interact accepts explicit and toggle intent', () {
      final open = Street3DPageMessage.parse(
        _page('door-interact', {'doorId': 'front', 'open': true}),
      );
      expect(open, isA<Street3DDoorInteract>());
      expect((open as Street3DDoorInteract).open, isTrue);
      final toggle = Street3DPageMessage.parse(
        _page('door-interact', {'doorId': 'front'}),
      ) as Street3DDoorInteract;
      expect(toggle.open, isNull);
    });

    test('room-change requires a bounded renderable room id', () {
      final changed = Street3DPageMessage.parse(
        _page('room-change', {'roomId': '客厅 一'}),
      );
      expect(changed, isA<Street3DRoomChange>());
      expect((changed as Street3DRoomChange).roomId, '客厅 一');
      for (final raw in [
        _page('room-change', {}),
        _page('room-change', {'roomId': 'x' * 65}),
        _page('room-change', {'roomId': 'a\x00b'}),
        _page('enter-home', {'doorId': 'x' * 65}),
        _page('door-interact', {'doorId': 'front', 'open': 'yes'}),
      ]) {
        expect(
          Street3DPageMessage.parse(raw),
          isA<Street3DInvalidMessage>(),
          reason: raw,
        );
      }
    });
  });

  group('R3/W3 home bridge additions', () {
    test('door-state adds revision and pendingClose only when provided', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final payload =
          _decode(
                host.doorState(
                  doorId: 'front',
                  state: 'open',
                  revision: 4,
                  pendingClose: true,
                ),
              )['payload']
              as Map;
      expect(payload, {
        'doorId': 'front',
        'state': 'open',
        'revision': 4,
        'pendingClose': true,
      });
      // pendingClose=false is still explicit when the caller supplies it.
      final closing =
          _decode(
                host.doorState(
                  doorId: 'front',
                  state: 'closed',
                  revision: 5,
                  pendingClose: false,
                ),
              )['payload']
              as Map;
      expect(closing, {
        'doorId': 'front',
        'state': 'closed',
        'revision': 5,
        'pendingClose': false,
      });
      // The legacy shape stays byte-identical.
      expect(
        (_decode(host.doorState(doorId: 'front', state: 'open'))['payload']
                as Map)
            .keys
            .toSet(),
        {'doorId', 'state'},
      );
      expect(
        () => host.doorState(doorId: 'front', state: 'open', revision: -1),
        throwsArgumentError,
      );
    });

    test('player emits indoor and cellId only for an interior correction', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final indoor =
          _decode(
                host.player(
                  seq: 2,
                  x: 1.5,
                  z: -0.5,
                  yaw: 0.25,
                  indoor: true,
                  cellId: 'living',
                ),
              )['payload']
              as Map;
      expect(indoor, {
        'seq': 2,
        'x': 1.5,
        'z': -0.5,
        'yaw': 0.25,
        'indoor': true,
        'cellId': 'living',
      });
      final street = _decode(host.player(seq: 3, x: 1, z: 2))['payload'] as Map;
      expect(street.keys.toSet(), {'seq', 'x', 'z'});
      expect(
        () => host.player(seq: 1, x: 0, z: 0, indoor: true, cellId: 'a\x00b'),
        throwsArgumentError,
      );
      expect(
        () => host.player(seq: 1, x: 0, z: 0, indoor: true, cellId: ''),
        throwsArgumentError,
      );
    });

    test('input parses optional indoor/cellId and rejects malformed ones', () {
      final indoor = Street3DPageMessage.parse(
        _page('input', {
          'seq': 7,
          'move': {'x': 0.5, 'z': -0.5},
          'indoor': true,
          'cellId': '客厅 一',
        }),
      );
      expect(indoor, isA<Street3DInput>());
      final parsed = indoor as Street3DInput;
      expect(parsed.indoor, isTrue);
      expect(parsed.cellId, '客厅 一');
      final legacy = Street3DPageMessage.parse(
        _page('input', {
          'seq': 8,
          'move': {'x': 0.0, 'z': 0.0},
        }),
      ) as Street3DInput;
      expect(legacy.indoor, isFalse);
      expect(legacy.cellId, isNull);
      for (final raw in [
        _page('input', {
          'seq': 1,
          'move': {'x': 0, 'z': 0},
          'indoor': 'yes',
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 0, 'z': 0},
          'cellId': 7,
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 0, 'z': 0},
          'cellId': 'x' * 65,
        }),
        _page('input', {
          'seq': 1,
          'move': {'x': 0, 'z': 0},
          'cellId': 'a\x00b',
        }),
      ]) {
        expect(
          Street3DPageMessage.parse(raw),
          isA<Street3DInvalidMessage>(),
          reason: raw,
        );
      }
    });

    test('home-presence sends plot-local residents under one envelope', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final envelope = _decode(
        host.homePresence(31, [
          Street3DResident(
            record: _record('alice'),
            label: '我',
            role: Street3DRole.self,
          ),
          Street3DResident(
            record: _record('ai-1'),
            label: '小鲸',
            role: Street3DRole.ownAi,
          ),
        ]),
      );
      expect(envelope['type'], 'home-presence');
      final payload = envelope['payload'] as Map;
      expect(payload['t'], 31);
      final residents = payload['residents'] as List;
      expect(residents, hasLength(2));
      expect((residents[0] as Map)['residentId'], 'alice');
      expect((residents[0] as Map)['role'], 'self');
      expect((residents[1] as Map)['label'], '小鲸');
      expect((residents[1] as Map)['role'], 'own_ai');
    });

    test('home carries authoritative doors atomically and omits them when empty', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final withDoors = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('alice'),
          residents: const [],
          roomId: 'room0',
          doors: const [
            WorldDoorState(
              doorId: 'front',
              state: 'open',
              revision: 3,
              pendingClose: true,
            ),
            WorldDoorState(
              doorId: 'back',
              state: 'closed',
              revision: 1,
              reason: 'locked_by_owner',
            ),
            // Duplicate ids and non-renderable ids are dropped, like residents.
            WorldDoorState(doorId: 'front', state: 'closed', revision: 9),
            WorldDoorState(doorId: 'bad\x00', state: 'open', revision: 1),
          ],
        ),
      );
      final payload = withDoors['payload'] as Map;
      expect(payload['doors'], [
        {
          'doorId': 'front',
          'state': 'open',
          'revision': 3,
          'pendingClose': true,
        },
        {
          'doorId': 'back',
          'state': 'closed',
          'reason': 'locked_by_owner',
          'revision': 1,
        },
      ]);

      final withoutDoors = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('alice'),
          residents: const [],
        ),
      );
      expect((withoutDoors['payload'] as Map).containsKey('doors'), isFalse);
    });
  });

  group('R3/W5 protocol v1.9 interactions, guest interior and recovery', () {
    test('version is 1.9 and hello-ack carries interactions on/off', () {
      expect(street3dProtocolVersion, '1.9');
      final host = Street3DHostMessages(clock: () => _clock);
      final on = _decode(host.helloAck(interactions: true))['payload'] as Map;
      expect(on['v'], '1.9');
      expect((on['config'] as Map)['interactions'], isTrue);
      final off = _decode(host.helloAck())['payload'] as Map;
      expect((off['config'] as Map)['interactions'], isFalse);
      // The page hello caps are read unchanged (interact is just another cap).
      final hello = _parse('hello', {
        'v': '1.9',
        'caps': [
          'tap',
          'camera',
          'stats',
          'focus',
          'theme',
          'home',
          'vrm',
          'interior',
          'interact',
        ],
        'renderer': {'webgl': 2},
      });
      expect(hello, isA<Street3DHello>());
      expect((hello as Street3DHello).caps, contains('interact'));
      expect(hello.compatible, isTrue);
    });

    test('home carries objects, safePoint, versions, epoch and controlGen', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final message = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('alice'),
          residents: const [],
          objects: const [
            WorldObjectState(
              objectId: 'light:room0:ceiling',
              kind: 'light',
              roomId: 'room0',
              revision: 0,
              state: 'on',
            ),
            WorldObjectState(
              objectId: 'furn:seat-1',
              kind: 'seat',
              roomId: 'room0',
              revision: 4,
              state: 'occupied',
              occupiedBySelf: true,
              x: 1.5,
              z: 2.5,
              yaw: 0.5,
            ),
            // Duplicate objectId dropped at the boundary.
            WorldObjectState(
              objectId: 'furn:seat-1',
              kind: 'seat',
              roomId: 'room0',
              revision: 9,
              state: 'available',
            ),
          ],
          safePoint: const WorldSafePoint(
            x: 10.5,
            z: -6.0,
            yaw: 0.25,
            roomId: 'room0',
            cellId: 'room0',
          ),
          layoutVersion: 2,
          generation: 5,
          epoch: 7,
          controlGen: 3,
          doors: const [
            WorldDoorState(doorId: 'front', state: 'locked', revision: 6),
          ],
        ),
      );
      final payload = message['payload'] as Map<String, Object?>;
      expect(payload['layoutVersion'], 2);
      expect(payload['generation'], 5);
      expect(payload['epoch'], 7);
      expect(payload['controlGen'], 3);
      expect(payload['safePoint'], {
        'x': 10.5,
        'z': -6.0,
        'yaw': 0.25,
        'roomId': 'room0',
        'cellId': 'room0',
      });
      final objects = payload['objects'] as List;
      expect(objects, hasLength(2));
      expect((objects[0] as Map)['objectId'], 'light:room0:ceiling');
      expect(objects[0], isNot(contains('x')));
      expect((objects[1] as Map)['occupiedBySelf'], true);
      expect((objects[1] as Map)['revision'], 4);
      expect((payload['doors'] as List).single, {
        'doorId': 'front',
        'state': 'locked',
        'revision': 6,
      });
      // No visitor fields on a self home.
      expect(payload.containsKey('viewerId'), isFalse);
      expect(payload.containsKey('hostSpaceId'), isFalse);
      expect(payload.containsKey('allowedInteractions'), isFalse);
      // Nothing supplied: the pre-W5 shape stays without objects/safePoint/versions.
      final plain = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('alice'),
          residents: const [],
        ),
      )['payload'] as Map<String, Object?>;
      expect(plain.containsKey('objects'), isFalse);
      expect(plain.containsKey('safePoint'), isFalse);
      expect(plain.containsKey('layoutVersion'), isFalse);
      expect(plain.containsKey('generation'), isFalse);
    });

    test('authorized guest home carries viewer, host space and scopes only', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final message = _decode(
        host.home(
          selfId: 'alice',
          layout: _layout('bob', rooms: 2),
          residents: [
            Street3DResident(
              record: _record('bob', spaceId: 'bob'),
              label: '阿青',
              role: Street3DRole.friend,
            ),
            Street3DResident(
              record: _record('ai-bob', spaceId: 'bob'),
              label: '小鲸',
              role: Street3DRole.ownAi,
            ),
            Street3DResident(
              record: _record('alice', spaceId: 'bob'),
              label: '我',
              role: Street3DRole.visitor,
            ),
            Street3DResident(
              record: _record('stranger', spaceId: 'bob'),
              label: '路人',
              role: Street3DRole.other,
            ),
          ],
          objects: const [
            WorldObjectState(
              objectId: 'furn:seat-1',
              kind: 'seat',
              roomId: 'room0',
              revision: 1,
              state: 'available',
            ),
          ],
          safePoint: const WorldSafePoint(x: 1, z: 2, roomId: 'room1'),
          layoutVersion: 1,
          generation: 2,
          hostSpaceId: 'bob',
          viewerId: 'alice',
          allowedInteractions: const ['door', 'light', 'seat', 'seat'],
          hostLabel: '阿青',
        ),
      );
      final payload = message['payload'] as Map<String, Object?>;
      expect(payload['viewerId'], 'alice');
      expect(payload['hostSpaceId'], 'bob');
      expect(payload['allowedInteractions'], ['door', 'light', 'seat']);
      final space = payload['space'] as Map<String, Object?>;
      expect(space['spaceId'], 'bob');
      expect(space['relation'], 'friend');
      expect(space['label'], '阿青');
      final residentIds = [
        for (final resident in payload['residents'] as List)
          (resident as Map)['residentId'],
      ];
      expect(residentIds, ['bob', 'ai-bob', 'alice']);
      expect(jsonEncode(payload), isNot(contains('路人')));

      // Self homes may not smuggle visitor fields.
      expect(
        () => host.home(
          selfId: 'alice',
          layout: _layout('alice'),
          residents: const [],
          hostSpaceId: 'bob',
          viewerId: 'alice',
          allowedInteractions: const ['door'],
        ),
        throwsArgumentError,
      );
      // Guests may never pick/place and must name a real other space.
      for (final scopes in [
        <String>[],
        ['door', 'item'],
        ['pick'],
      ]) {
        expect(
          () => host.home(
            selfId: 'alice',
            layout: _layout('bob'),
            residents: const [],
            hostSpaceId: 'bob',
            viewerId: 'alice',
            allowedInteractions: scopes,
          ),
          throwsArgumentError,
          reason: '$scopes',
        );
      }
      expect(
        () => host.home(
          selfId: 'alice',
          layout: _layout('bob'),
          residents: const [],
          hostSpaceId: 'alice',
          viewerId: 'alice',
          allowedInteractions: const ['door'],
        ),
        throwsArgumentError,
      );
      expect(
        () => host.home(
          selfId: 'bob',
          layout: _layout('bob'),
          residents: const [],
          hostSpaceId: 'bob',
          viewerId: 'alice',
          allowedInteractions: const ['door'],
        ),
        throwsArgumentError,
      );
    });

    test('interact-state encodes completed and rejected receipts', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final done = _decode(
        host.interactState(
          requestId: 'req-1',
          commandId: 'w5-1',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          status: 'completed',
          state: 'occupied',
          objectRevision: 4,
          claimId: 'claim-1',
          slotId: '0',
          landing: const WorldInteractLanding(
            roomId: 'room0',
            x: 1.5,
            z: 2.5,
            yaw: 0.5,
          ),
          layoutVersion: 2,
          generation: 3,
          controlGen: 7,
        ),
      );
      expect(done['type'], 'interact-state');
      expect(done['payload'], {
        'requestId': 'req-1',
        'commandId': 'w5-1',
        'action': 'seat.sit',
        'objectId': 'furn:seat-1',
        'status': 'completed',
        'state': 'occupied',
        'objectRevision': 4,
        'claimId': 'claim-1',
        'slotId': '0',
        'landing': {'roomId': 'room0', 'x': 1.5, 'z': 2.5, 'yaw': 0.5},
        'layoutVersion': 2,
        'generation': 3,
        'controlGen': 7,
      });
      final rejected = _decode(
        host.interactState(
          commandId: 'w5-2',
          action: 'item.place',
          objectId: 'furn:item-1',
          status: 'rejected',
          reason: 'out_of_room',
          objectRevision: 5,
          layoutVersion: 2,
        ),
      )['payload'] as Map<String, Object?>;
      expect(rejected['status'], 'rejected');
      expect(rejected['reason'], 'out_of_room');
      expect(rejected['objectRevision'], 5);
      expect(rejected.containsKey('requestId'), isFalse);
      expect(rejected.containsKey('state'), isFalse);
      expect(rejected.containsKey('landing'), isFalse);

      expect(
        () => host.interactState(
          commandId: 'w5-3',
          action: 'jump',
          objectId: 'furn:seat-1',
          status: 'completed',
          state: 'occupied',
          objectRevision: 1,
          layoutVersion: 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => host.interactState(
          commandId: 'w5-3',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          status: 'completed',
          objectRevision: 1,
          layoutVersion: 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => host.interactState(
          commandId: 'w5-3',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          status: 'rejected',
          reason: 'nope',
          objectRevision: 1,
          layoutVersion: 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => host.interactState(
          commandId: 'w5-3',
          action: 'seat.sit',
          objectId: 'furn:seat-1',
          status: 'rejected',
          reason: 'seat_occupied',
          objectRevision: 1,
          layoutVersion: 1,
          slotId: 'bad slot',
        ),
        throwsArgumentError,
      );
    });

    test('object-state encodes the full snapshot and enforces the 96 cap', () {
      final host = Street3DHostMessages(clock: () => _clock);
      final message = _decode(
        host.objectState(
          objects: const [
            WorldObjectState(
              objectId: 'light:room0:ceiling',
              kind: 'light',
              roomId: 'room0',
              revision: 1,
              state: 'off',
            ),
            WorldObjectState(
              objectId: 'furn:item-1',
              kind: 'item',
              roomId: 'room0',
              revision: 2,
              state: 'placed',
              x: 1.0,
              z: 2.0,
              yaw: 0.0,
            ),
          ],
          layoutVersion: 3,
          generation: 4,
        ),
      );
      expect(message['type'], 'object-state');
      expect(message['payload'], {
        'layoutVersion': 3,
        'generation': 4,
        'objects': [
          {
            'objectId': 'light:room0:ceiling',
            'kind': 'light',
            'roomId': 'room0',
            'revision': 1,
            'state': 'off',
          },
          {
            'objectId': 'furn:item-1',
            'kind': 'item',
            'roomId': 'room0',
            'revision': 2,
            'state': 'placed',
            'x': 1.0,
            'z': 2.0,
            'yaw': 0.0,
          },
        ],
      });
      expect(
        () => host.objectState(
          objects: [
            for (var i = 0; i < 97; i++)
              WorldObjectState(
                objectId: 'furn:item-$i',
                kind: 'item',
                roomId: 'room0',
                revision: 0,
                state: 'placed',
              ),
          ],
          layoutVersion: 1,
          generation: 0,
        ),
        throwsArgumentError,
      );
    });

    test('page interact parses the full fixed-action request', () {
      final parsed = _parse('interact', {
        'requestId': 'req-1',
        'action': 'item.place',
        'objectId': 'furn:item-1',
        'target': {'x': 1.5, 'z': -2.25, 'yaw': 0.5},
        'expectedObjectRevision': 4,
        'layoutVersion': 2,
        'slotId': '@carry',
        'generation': 3,
        'controlGen': 7,
      });
      expect(parsed, isA<Street3DInteract>());
      final interact = parsed as Street3DInteract;
      expect(interact.requestId, 'req-1');
      expect(interact.action, 'item.place');
      expect(interact.objectId, 'furn:item-1');
      expect(interact.target?.x, 1.5);
      expect(interact.target?.z, -2.25);
      expect(interact.target?.yaw, 0.5);
      expect(interact.expectedObjectRevision, 4);
      expect(interact.layoutVersion, 2);
      expect(interact.slotId, '@carry');
      expect(interact.generation, 3);
      expect(interact.controlGen, 7);

      final minimal = _parse('interact', {
        'requestId': 'req-2',
        'action': 'light.toggle',
        'objectId': 'light:ldk:ceiling',
      });
      expect(minimal, isA<Street3DInteract>());
      expect((minimal as Street3DInteract).target, isNull);
      expect(minimal.slotId, isNull);

      for (final bad in <Map<String, Object?>>[
        {'requestId': 'req-1', 'action': 'jump', 'objectId': 'furn:a'},
        {'requestId': 'req-1', 'action': 'seat.sit', 'objectId': 'bad id'},
        {'requestId': '', 'action': 'seat.sit', 'objectId': 'furn:a'},
        {
          'requestId': 'req-1',
          'action': 'seat.sit',
          'objectId': 'furn:a',
          'slotId': 'bad slot',
        },
        {
          'requestId': 'req-1',
          'action': 'item.place',
          'objectId': 'furn:a',
          'target': {'x': 1, 'z': 2, 'y': 3},
        },
        {
          'requestId': 'req-1',
          'action': 'item.place',
          'objectId': 'furn:a',
          'target': {'x': '1', 'z': 2},
        },
        {
          'requestId': 'req-1',
          'action': 'seat.sit',
          'objectId': 'furn:a',
          'expectedObjectRevision': -1,
        },
        {
          'requestId': 'req-1',
          'action': 'seat.sit',
          'objectId': 'furn:a',
          'controlGen': '7',
        },
      ]) {
        expect(
          _parse('interact', bad),
          isA<Street3DInvalidMessage>(),
          reason: '$bad',
        );
      }
    });

    test('unified reason copy follows the contract table', () {
      expect(street3dReasonText('seat_occupied'), '这个座位刚有人坐下');
      expect(street3dReasonText('too_far'), '离得太远');
      for (final reason in const [
        'out_of_room',
        'furniture_collision',
        'door_zone_blocked',
        'object_overlap',
        'no_landing',
      ]) {
        expect(street3dReasonText(reason), '这里放不下', reason: reason);
      }
      expect(street3dReasonText('stale_object_revision'), '状态已变化，请重试');
      expect(street3dReasonText('stale_layout'), '房间布局已变化，请重试');
      expect(street3dReasonText('blocked'), '已没有互动权限');
      expect(street3dReasonText('host_absent'), '主人不在，稍后再试');
      expect(street3dReasonText('claim_expired'), '占用已过期，请重试');
      expect(street3dReasonText('not_a_reason'), '现在不能这样做');
      expect(street3dReasonText(null), '现在不能这样做');
    });
  });
}
