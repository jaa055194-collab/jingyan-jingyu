/// 街景生活 presence 映射测试：可选 label/status 解析、居民标签=状态、
/// 屏幕状态卡显示她在场/位置，宿主不可达显示「离开」，且既有协议上限不变。
library;

import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 11, 30, 1);
const _down = HostRequestException(Failure(FailureCode.unavailable, 'down'));
const _hello = <String, Object?>{
  'v': '1.0',
  'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

WorldPresenceRecord _record(
  String id, {
  String spaceId = 'alice',
  String? label,
  WorldPresenceStatus? status,
}) => WorldPresenceRecord(
  residentId: id,
  spaceId: spaceId,
  x: 1,
  y: 0,
  z: -3,
  motion: 'walk',
  updatedAt: _now,
  label: label,
  status: status,
);

WorldSpaceLayout _layout(String id) => WorldSpaceLayout(
  spaceId: id,
  version: 1,
  style: 'seaside',
  mainColor: null,
  rooms: const [],
  updatedAt: _now,
);

Street3DStreet _street() => Street3DStreet(
  spaces: [
    Street3DSpace(
      layout: _layout('alice'),
      slot: 0,
      label: '我的别墅',
      relation: Street3DRelation.self,
    ),
    Street3DSpace(
      layout: _layout('ai-1'),
      slot: 1,
      label: '小鲸的小屋',
      relation: Street3DRelation.ownAi,
    ),
  ],
  people: const {
    'alice': Street3DPerson('我', Street3DRole.self),
    'ai-1': Street3DPerson('小鲸', Street3DRole.ownAi),
  },
);

void main() {
  group('host presence life fields', () {
    test('label and status are optional and parsed when present', () {
      final plain = WorldPresenceRecord.fromJson({
        'residentId': 'ai-1',
        'spaceId': 'alice',
        'position': {'x': 1, 'y': 0, 'z': -2},
        'motion': 'idle',
        'updatedAt': '2026-11-30T01:00:00.000Z',
      });
      expect(plain.label, isNull);
      expect(plain.status, isNull);

      final life = WorldPresenceRecord.fromJson({
        'residentId': 'ai-1',
        'spaceId': 'alice',
        'position': {'x': 1, 'y': 0, 'z': -2},
        'motion': 'idle',
        'updatedAt': '2026-11-30T01:00:00.000Z',
        'label': '在家看书',
        'status': 'busy',
      });
      expect(life.label, '在家看书');
      expect(life.status, WorldPresenceStatus.busy);
    });

    test('a label over 32 characters or an unknown status is rejected', () {
      Map<String, Object?> json({
        Object? label = '在家看书',
        Object? status = 'online',
      }) => {
        'residentId': 'ai-1',
        'spaceId': 'alice',
        'position': {'x': 1, 'y': 0, 'z': -2},
        'motion': 'idle',
        'updatedAt': '2026-11-30T01:00:00.000Z',
        'label': label,
        'status': status,
      };
      expect(
        () => WorldPresenceRecord.fromJson(json(label: '鲸' * 33)),
        throwsFormatException,
      );
      expect(
        () => WorldPresenceRecord.fromJson(json(label: '  ')),
        throwsFormatException,
      );
      expect(
        () => WorldPresenceRecord.fromJson(json(status: 'sleeping')),
        throwsFormatException,
      );
    });
  });

  group('street resident label', () {
    const street = Street3DStreet(
      spaces: [],
      people: {'ai-1': Street3DPerson('小鲸', Street3DRole.ownAi)},
    );

    test('the host life label is the resident tag; offline/away is 离开', () {
      expect(
        street.resident(_record('ai-1', label: '在家看书')).label,
        '在家看书',
      );
      expect(
        street.resident(
          _record('ai-1', label: '离线', status: WorldPresenceStatus.offline),
        ).label,
        '离开',
      );
      expect(
        street.resident(_record('ai-1', status: WorldPresenceStatus.away)).label,
        '离开',
      );
    });

    test('without life fields the street keeps the account name', () {
      final resident = street.resident(_record('ai-1'));
      expect(resident.label, '小鲸');
      expect(resident.role, Street3DRole.ownAi);
      final stranger = street.resident(_record('zed'));
      expect(stranger.label, isNull);
      expect(stranger.role, Street3DRole.other);
    });

    test('the protocol still cuts resident labels to 32 characters', () {
      final resident = Street3DResident(
        record: _record('ai-1'),
        label: '离开${'·看书' * 12}',
      );
      final json = resident.toJson();
      expect((json['label'] as String).runes.length, 32);
      expect(json['status'], isNull);
    });
  });

  group('street screen status card', () {
    late _Source source;
    late _Harness harness;

    setUp(() {
      source = _Source(
        _street(),
        records: [
          _record(
            'ai-1',
            spaceId: 'ai-1',
            label: '在家看书',
            status: WorldPresenceStatus.online,
          ),
        ],
      );
      harness = _Harness(source);
    });

    testWidgets('shows where she is and how she is from the same presence', (
      tester,
    ) async {
      final page = await harness.connect(tester);
      // The resident tag in the page message is her life status, not a guess.
      final residents =
          page.payloads('presence').single['residents'] as List;
      final hers = residents.cast<Map<String, Object?>>().firstWhere(
        (row) => row['residentId'] == 'ai-1',
      );
      expect(hers['label'], '在家看书');

      page.say('ready', {'restored': false, 'spaces': 2, 'residents': 1});
      await tester.pump();
      expect(find.byKey(const Key('street3d-her-status')), findsOneWidget);
      expect(find.text('小鲸'), findsOneWidget);
      expect(find.text('在家看书'), findsOneWidget);
      expect(find.text('在 小鲸的小屋'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an unreachable host shows her as away, with no invented place', (
      tester,
    ) async {
      final page = await harness.connect(tester);
      page.say('ready', {'restored': false, 'spaces': 2, 'residents': 1});
      await tester.pump();
      expect(find.text('在家看书'), findsOneWidget);

      source.presenceError = _down;
      // One successful poll happened on connect; four failed polls then cross
      // the screen's quiet threshold and switch her status to 离开.
      await tester.pump(const Duration(milliseconds: 2000));
      expect(find.text('离开'), findsOneWidget);
      expect(find.textContaining('宿主不在线'), findsOneWidget);
      expect(find.text('在 小鲸的小屋'), findsNothing);
      expect(find.text('在家看书'), findsNothing);

      source.presenceError = null;
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('在家看书'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a street without the owner AI shows no status card', (
      tester,
    ) async {
      final plain = _Source(
        Street3DStreet(
          spaces: _street().spaces,
          people: const {'alice': Street3DPerson('我', Street3DRole.self)},
        ),
        records: [_record('alice')],
      );
      await _Harness(plain).connect(tester);
      expect(find.byKey(const Key('street3d-her-status')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('leaving the shown street is stated, not guessed', (tester) async {
      source.records = const [];
      final page = await harness.connect(tester);
      page.say('ready', {'restored': false, 'spaces': 2, 'residents': 0});
      await tester.pump();
      expect(find.byKey(const Key('street3d-her-status')), findsOneWidget);
      expect(find.textContaining('不在已显示的街区里'), findsOneWidget);
      expect(find.textContaining('在家看书'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}

class _Source implements Street3DDataSource {
  _Source(this.street, {this.records = const []});

  final Street3DStreet street;
  List<WorldPresenceRecord> records;
  Object? loadError;
  Object? presenceError;

  @override
  Future<Street3DStreet> loadStreet() async {
    final error = loadError;
    if (error != null) throw error;
    return street;
  }

  @override
  Future<List<WorldPresenceRecord>> presence(List<String> spaceIds) async {
    final error = presenceError;
    if (error != null) throw error;
    return records;
  }
}

/// Stands in for the WebView: records what the screen sends and lets a test
/// speak for the page.
class _Surface implements Street3DSurface {
  final _page = StreamController<String>.broadcast(sync: true);
  final _failures = StreamController<Street3DSurfaceFailure>.broadcast(
    sync: true,
  );
  final sent = <Map<String, Object?>>[];

  @override
  Stream<String> get messages => _page.stream;

  @override
  Stream<Street3DSurfaceFailure> get failures => _failures.stream;

  @override
  Future<void> send(String json) async {
    sent.add(jsonDecode(json) as Map<String, Object?>);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  void dispose() {}

  List<Map<String, Object?>> payloads(String type) => [
    for (final message in sent)
      if (message['type'] == type) message['payload'] as Map<String, Object?>,
  ];

  void say(String type, Map<String, Object?> payload) => _page.add(
    jsonEncode({
      'v': 1,
      'type': type,
      'ts': 1764115200000,
      'payload': payload,
    }),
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
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => widget.onCreated(surface),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _Harness {
  _Harness(this.source);

  final _Source source;
  final surfaces = <_Surface>[];

  Widget app() => MaterialApp(
    home: Street3DScreen(
      source: source,
      surfaceBuilder: (context, onCreated) => _View(onCreated, () {
        final surface = _Surface();
        surfaces.add(surface);
        return surface;
      }),
    ),
  );

  Future<_Surface> connect(WidgetTester tester) async {
    await tester.pumpWidget(app());
    await tester.pump();
    final page = surfaces.last;
    page.say('hello', _hello);
    await tester.pump();
    return page;
  }
}