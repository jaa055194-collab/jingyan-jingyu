/// 街景生活 presence 映射测试：可选 label/status 解析、居民标签=状态、
/// 屏幕状态卡显示她在场/位置，宿主不可达显示「离开」，且既有协议上限不变。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter/services.dart';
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
      expect(street.resident(_record('ai-1', label: '在家看书')).label, '在家看书');
      expect(
        street
            .resident(
              _record('ai-1', label: '离线', status: WorldPresenceStatus.offline),
            )
            .label,
        '离开',
      );
      expect(
        street
            .resident(_record('ai-1', status: WorldPresenceStatus.away))
            .label,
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

  group('R3/U1 W5 overlay accessibility', () {
    Street3DStreet offlineStreet() {
      final online = _street();
      return Street3DStreet(
        spaces: [
          ...online.spaces,
          Street3DSpace(
            layout: _layout('ai-2'),
            slot: 2,
            label: '小星的小屋',
            relation: Street3DRelation.ownAi,
          ),
          Street3DSpace(
            layout: _layout('ai-3'),
            slot: 3,
            label: '小澜的小屋',
            relation: Street3DRelation.ownAi,
          ),
        ],
        people: const {
          'alice': Street3DPerson('我', Street3DRole.self),
          'ai-1': Street3DPerson('小鲸', Street3DRole.ownAi),
          'ai-2': Street3DPerson('小星', Street3DRole.ownAi),
          'ai-3': Street3DPerson('小澜', Street3DRole.ownAi),
        },
        offline: true,
        cachedAt: DateTime.utc(2026, 11, 30, 3, 25),
        pendingVillaSync: true,
        syncNotice: '别墅布局同步冲突，稍后重试',
      );
    }

    /// The on-screen rect: when 200% text makes the overlay taller than the
    /// screen, the bottom group scrolls, so a banner's laid-out rect can reach
    /// above its clipped viewport without covering anything.
    Rect visibleRect(WidgetTester tester, Finder finder) {
      var rect = tester.getRect(finder);
      tester.element(finder).visitAncestorElements((ancestor) {
        final widget = ancestor.widget;
        if (widget is SingleChildScrollView) {
          rect = rect.intersect(tester.getRect(find.byWidget(widget)));
          return false;
        }
        return true;
      });
      return rect;
    }

    Future<_Surface> showOfflineWithHer(
      WidgetTester tester,
      Size logicalSize,
    ) async {
      tester.view.physicalSize = logicalSize;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final source = _Source(
        offlineStreet(),
        records: [
          _record(
            'ai-1',
            spaceId: 'ai-1',
            label: '在家看书',
            status: WorldPresenceStatus.online,
          ),
          _record(
            'ai-2',
            spaceId: 'ai-2',
            label: '在院子里散步',
            status: WorldPresenceStatus.online,
          ),
          _record(
            'ai-3',
            spaceId: 'ai-3',
            label: '在客厅休息',
            status: WorldPresenceStatus.online,
          ),
        ],
      );
      final page = await _Harness(source).connect(tester);
      page.say('ready', {'restored': false, 'spaces': 2, 'residents': 1});
      await tester.pump();
      return page;
    }

    testWidgets(
      '200% text at 360/390dp: the offline banner never covers her status card',
      (tester) async {
        for (final size in [
          const Size(360, 800),
          const Size(390, 800),
          const Size(360, 640),
        ]) {
          await showOfflineWithHer(tester, size);
          final herFinder = find.byKey(const Key('street3d-her-status'));
          final bannerFinder = find.byKey(const Key('street3d-banner'));
          expect(herFinder, findsOneWidget, reason: 'size $size');
          expect(bannerFinder, findsOneWidget, reason: 'size $size');
          expect(find.text('在家看书'), findsOneWidget, reason: 'size $size');
          final her = visibleRect(tester, herFinder);
          final banner = visibleRect(tester, bannerFinder);
          expect(
            her.overlaps(banner),
            isFalse,
            reason: 'size $size: her $her vs banner $banner',
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'size $size must not overflow',
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
        }
      },
    );

    testWidgets('the offline banner is an accessibility live region', (
      tester,
    ) async {
      await showOfflineWithHer(tester, const Size(360, 800));
      final liveRegion = find.ancestor(
        of: find.byKey(const Key('street3d-banner')),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && (widget.properties.liveRegion ?? false),
        ),
      );
      expect(liveRegion, findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('U1 overlay leaves the empty 3D canvas tappable', (
      tester,
    ) async {
      _View.taps = 0;
      await showOfflineWithHer(tester, const Size(360, 800));
      await tester.tapAt(const Offset(180, 400));
      expect(_View.taps, 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'U1 capture: 3D offline banner and her status at 200% text',
      skip:
          !const bool.fromEnvironment('U1_CAPTURE') ||
          !const {
            'before',
            'after',
          }.contains(const String.fromEnvironment('CAPTURE_STAGE')),
      (tester) async {
        const stage = String.fromEnvironment('CAPTURE_STAGE');
        const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
        const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
        expect(cjk, isNotEmpty);
        expect(icons, isNotEmpty);
        for (final (family, path) in [
          ('Roboto', cjk),
          ('Ahem', cjk),
          ('FlutterTest', cjk),
          ('MaterialIcons', icons),
        ]) {
          final bytes = File(path).readAsBytesSync();
          await (FontLoader(
            family,
          )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
        }
        await showOfflineWithHer(tester, const Size(360, 640));
        final her = visibleRect(
          tester,
          find.byKey(const Key('street3d-her-status')),
        );
        final banner = visibleRect(
          tester,
          find.byKey(const Key('street3d-banner')),
        );
        expect(her.overlaps(banner), stage == 'before');
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const Key('street3d-capture')),
          matchesGoldenFile(
            '../evidence/r3/batch2/U1/capture/$stage-3d-offline-her-360x640-2x.png',
          ),
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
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
      final residents = page.payloads('presence').single['residents'] as List;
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

    testWidgets(
      'an unreachable host shows her as away, with no invented place',
      (tester) async {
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
      },
    );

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

    testWidgets('leaving the shown street is stated, not guessed', (
      tester,
    ) async {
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
    jsonEncode({'v': 1, 'type': type, 'ts': 1764115200000, 'payload': payload}),
  );
}

class _View extends StatefulWidget {
  const _View(this.onCreated, this.make);

  final ValueChanged<Street3DSurface> onCreated;
  final _Surface Function() make;
  static int taps = 0;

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
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: () => _View.taps++,
    child: const SizedBox.expand(),
  );
}

class _Harness {
  _Harness(this.source);

  final _Source source;
  final surfaces = <_Surface>[];

  Widget app() => RepaintBoundary(
    key: const Key('street3d-capture'),
    child: MaterialApp(
      home: Street3DScreen(
        source: source,
        surfaceBuilder: (context, onCreated) => _View(onCreated, () {
          final surface = _Surface();
          surfaces.add(surface);
          return surface;
        }),
      ),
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
