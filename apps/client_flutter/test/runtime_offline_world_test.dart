import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/street3d_screen.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture;
import 'support/offline_phase_fixture.dart';

const _self = 'alice';
const _ai = 'ai-nova';
const _friend = 'bob';
const _selfText = '我的加密别墅';
const _friendText = '好友别墅不应落盘';

/// Counts read-aloud playback attempts; the offline world phase must not reach
/// any audio path.
class _CountingRuntime extends ClientRuntime {
  _CountingRuntime({super.localVault});

  int voiceCalls = 0;

  @override
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    voiceCalls++;
  }

  @override
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    voiceCalls++;
  }
}

Map<String, Object?> _layoutJson({
  required String spaceId,
  required int version,
  required String style,
  required String roomName,
}) => {
  'spaceId': spaceId,
  'version': version,
  'style': style,
  'mainColor': null,
  'rooms': [
    {
      'roomId': 'room-1',
      'name': roomName,
      'furniture': [
        {
          'itemId': 'item-1',
          'assetId': 'preset:seaside',
          'x': 0.0,
          'y': 0.0,
          'z': 0.0,
          'rotation': 0.0,
        },
      ],
    },
  ],
  'updatedAt': DateTime.utc(2026, 11, 20, 8).toIso8601String(),
};

Map<String, Object?> _presenceJson({
  required String residentId,
  required String spaceId,
  required double x,
  required double z,
  String motion = 'idle',
}) => {
  'residentId': residentId,
  'spaceId': spaceId,
  'position': {'x': x, 'y': 0.0, 'z': z},
  'motion': motion,
  'updatedAt': '2026-11-20T08:00:00.000Z',
};

const _hello = <String, Object?>{
  'v': '1.0',
  'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
  'limits': {'maxSpaces': 12, 'maxResidents': 8, 'maxResidentsPerMessage': 32},
  'renderer': {'three': 'r160', 'webgl': 2},
};

/// Stands in for the Android WebView: records what the page is sent and lets
/// the test speak for the page (same shape as the street screen tests).
class _FakeSurface implements Street3DSurface {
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
  Future<void> send(String json) async =>
      sent.add(jsonDecode(json) as Map<String, Object?>);

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  void dispose() {}

  List<String> get types => [
    for (final message in sent) message['type'] as String,
  ];

  List<Map<String, Object?>> payloads(String type) => [
    for (final message in sent)
      if (message['type'] == type) message['payload'] as Map<String, Object?>,
  ];

  void say(String type, Map<String, Object?> payload) => _page.add(
    jsonEncode({'v': 1, 'type': type, 'ts': 1764115200000, 'payload': payload}),
  );
}

class _FakeSurfaceView extends StatefulWidget {
  const _FakeSurfaceView(this.onCreated, this.make);

  final ValueChanged<Street3DSurface> onCreated;
  final _FakeSurface Function() make;

  @override
  State<_FakeSurfaceView> createState() => _FakeSurfaceViewState();
}

class _FakeSurfaceViewState extends State<_FakeSurfaceView> {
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

/// Synthetic world host: self + own AI + a friend. It can be switched offline
/// without closing the socket, and it enforces CAS on the villa PUT so the
/// replay's `expectedVersion` is observable.
class _WorldHost {
  _WorldHost(this.fixture);

  final Fixture fixture;
  bool online = true;

  final layouts = <String, Map<String, Object?>>{
    _self: _layoutJson(
      spaceId: _self,
      version: 1,
      style: 'seaside',
      roomName: _selfText,
    ),
    _ai: _layoutJson(
      spaceId: _ai,
      version: 1,
      style: 'modern',
      roomName: 'AI 小屋',
    ),
    _friend: _layoutJson(
      spaceId: _friend,
      version: 1,
      style: 'forest',
      roomName: _friendText,
    ),
  };

  /// Space id -> resident rows. The owner's own space also shows the friend as
  /// a visitor, which the encrypted cache must drop.
  final presence = <String, List<Map<String, Object?>>>{
    _self: [
      _presenceJson(residentId: _self, spaceId: _self, x: 1, z: 2),
      _presenceJson(residentId: _friend, spaceId: _self, x: 8, z: 9),
    ],
    _ai: [_presenceJson(residentId: _ai, spaceId: _ai, x: 3, z: 4)],
    _friend: [_presenceJson(residentId: _friend, spaceId: _friend, x: 6, z: 7)],
  };

  final puts = <Map<String, Object?>>[];

  static Future<_WorldHost> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _WorldHost(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<void> serve(HttpRequest request) async {
    final method = request.method;
    final path = request.uri.path;
    String? body;
    if (method == 'POST' || method == 'PUT') {
      body = await utf8.decoder.bind(request).join();
    } else {
      await request.drain<void>();
    }
    if (!online) {
      return replyJson(request, {'error': 'unavailable'}, status: 503);
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return replyJson(request, {'error': 'forbidden'}, status: 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.ownAiAccounts) {
      return replyJson(request, [
        {'accountId': _ai, 'displayName': '小鲸AI', 'disabled': false},
      ]);
    }
    if (method == 'GET' && path == Routes.friends) {
      return replyJson(request, [
        {'accountId': _friend, 'displayName': 'Bob', 'state': 'friends'},
      ]);
    }

    final layout = RegExp(r'^/api/v1/world/spaces/([^/]+)/layout$')
        .firstMatch(path);
    if (layout != null) {
      final spaceId = layout.group(1)!;
      if (method == 'GET') {
        final stored = layouts[spaceId];
        if (stored == null) {
          return replyJson(request, {'error': 'not_found'}, status: 404);
        }
        return replyJson(request, stored);
      }
      if (method == 'PUT') {
        final json = (jsonDecode(body!) as Map).cast<String, Object?>();
        puts.add(json);
        // Only the owner may write their own layout.
        if (spaceId != _self) {
          return replyJson(request, {'error': 'not_found'}, status: 404);
        }
        final current = layouts[_self]!;
        if (json['expectedVersion'] != current['version']) {
          return replyJson(request, {'error': 'conflict'}, status: 409);
        }
        final next = _layoutJson(
          spaceId: _self,
          version: (current['version']! as int) + 1,
          style: json['style']! as String,
          roomName: _selfText,
        );
        layouts[_self] = next;
        return replyJson(request, next);
      }
    }

    final presencePath = RegExp(r'^/api/v1/world/spaces/([^/]+)/presence$')
        .firstMatch(path);
    if (method == 'GET' && presencePath != null) {
      final spaceId = presencePath.group(1)!;
      return replyJson(request, {
        'positions': presence[spaceId] ?? const <Object?>[],
      });
    }
    return replyJson(request, {'error': 'not_found'}, status: 404);
  }
}

Future<void> _openAndRefresh(ClientRuntime runtime) async {
  await runtime.initialize();
  runtime.reconnect?.cancel();
  await runtime.refreshConversations();
}

/// Lets both the widget-test frame queue and the repository's real-event-loop
/// futures progress. The runtime and its encrypted storage are created inside
/// [WidgetTester.runAsync], so cached reads resolve on the real microtask loop
/// while the page rebuild needs a pumped frame.
Future<void> _pumpFor(
  WidgetTester tester, {
  int rounds = 20,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'offline world shows cached self+AI villas, freezes presence and syncs the villa once',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _WorldHost.start();
      final vault = MemoryVault();
      final first = _CountingRuntime(localVault: vault);
      try {
        await _openAndRefresh(first);
        expect(first.authenticated, isTrue);
        expect(first.online, isTrue);
        // A first online session must learn and persist its own AI directory so
        // the encrypted world cache can name the owner's own villas offline.
        // (The runtime does this automatically only on Android; the desktop
        // shell exposes the same read through loadOwnAi.)
        await first.loadOwnAi();
        expect(first.ownAiAccounts.map((ai) => ai.accountId), [
          _ai,
        ], reason: 'own-AI directory read error: ${first.error}');
        expect(first.offlineWorld, isNotNull);

        final onlineStreet = await first.offlineWorld!.loadStreet();
        expect(
          onlineStreet.spaceIds,
          containsAll(<String>[_self, _ai]),
          reason: 'self and own-AI villas come from the host while online',
        );
        final onlinePresence = await first.offlineWorld!.presence([
          _self,
          _ai,
          _friend,
        ]);
        expect(
          onlinePresence.map((record) => record.residentId).toSet(),
          containsAll(<String>[_self, _ai, _friend]),
        );
        final friendPresence = onlinePresence.where(
          (record) => record.residentId == _friend,
        );
        expect(friendPresence, isNotEmpty);
        expect(friendPresence.first.x, 8);
        first.dispose();
      } catch (_) {
        first.dispose();
        rethrow;
      }

      // Same device snapshot (the in-memory vault), host unreachable.
      host.online = false;
      final second = _CountingRuntime(localVault: vault);
      try {
        await _openAndRefresh(second);
        expect(second.authenticated, isTrue);
        expect(second.online, isFalse);
        // The account snapshot restores the own-AI directory offline.
        expect(second.ownAiAccounts.map((ai) => ai.accountId), [_ai]);
        expect(second.offlineWorld, isNotNull);

        final offlineStreet = await second.offlineWorld!.loadStreet();
        expect(offlineStreet.offline, isTrue);
        expect(offlineStreet.cachedAt, isNotNull);
        expect(offlineStreet.spaceIds, hasLength(2));
        expect(offlineStreet.spaceIds, containsAll(<String>[_self, _ai]));
        expect(offlineStreet.spaceIds, isNot(contains(_friend)));
        expect(offlineStreet.people.keys, isNot(contains(_friend)));
        expect(offlineStreet.pendingVillaSync, isFalse);

        // Presence is the last known local snapshot, filtered to self + own AI.
        final frozen = await second.offlineWorld!.presence([_self, _ai]);
        expect(frozen, isNotEmpty);
        expect(frozen.map((record) => record.residentId).toSet(), <String>{
          _self,
          _ai,
        });
        final selfRecord = frozen.firstWhere(
          (record) => record.residentId == _self,
        );
        expect((selfRecord.x, selfRecord.z), (1, 2));

        // Saving the villa offline is a local operation with a pending overlay.
        await second.saveOwnVilla(style: 'forest');
        expect(second.error, isNull);
        expect(second.offlineWorld!.pendingVillaSync, isTrue);
        expect(second.offlineWorld!.cachedOwnVilla?.style, 'forest');
        expect(host.puts, isEmpty);

        // Reconnecting replays the pending layout exactly once with the version
        // that was read online (CAS expectedVersion).
        host.online = true;
        await second.refreshConversations();
        expect(second.online, isTrue);
        expect(host.puts, hasLength(1));
        expect(host.puts.single['expectedVersion'], 1);
        expect(host.puts.single['style'], 'forest');
        expect(second.offlineWorld!.pendingVillaSync, isFalse);
        expect(host.layouts[_self]!['version'], 2);
        expect(host.layouts[_self]!['style'], 'forest');
        expect(second.offlineWorld!.cachedOwnVilla?.style, 'forest');

        // A repeated refresh must not replay an acknowledged layout.
        await second.refreshConversations();
        expect(host.puts, hasLength(1));
        expect(second.voiceCalls, 0, reason: 'offline world must stay silent');

        // Privacy: the encrypted account snapshot carries no friend id/text or
        // friend position, and the vault is the only place it lives.
        final snapshot = jsonEncode(await second.storage.read());
        expect(snapshot, contains(_selfText));
        expect(snapshot, isNot(contains(_friend)));
        expect(snapshot, isNot(contains(_friendText)));
        expect(snapshot, isNot(contains('"x":8.0')));
        expect(snapshot, isNot(contains('Bob')));
        expect(vault.records, isNotEmpty);
        for (final file
            in host.fixture.root.listSync(recursive: true).whereType<File>()) {
          final text = file.readAsStringSync();
          expect(
            text,
            isNot(contains(_friend)),
            reason: 'no plaintext file may carry the friend identity',
          );
          expect(
            text,
            isNot(contains(_friendText)),
            reason: 'no plaintext file may carry the friend villa',
          );
        }
      } finally {
        second.dispose();
      }
    },
  );

  test(
    'world source stays absent without an authenticated session',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _WorldHost.start();
      host.fixture.secure = null;
      final runtime = _CountingRuntime();
      try {
        await runtime.initialize();
        runtime.reconnect?.cancel();
        expect(runtime.authenticated, isFalse);
        expect(runtime.offlineWorld, isNull);
        expect(runtime.offlineMoments, isNull);
        await expectLater(runtime.saveOwnVilla(style: 'forest'), completes);
        expect(runtime.error, isNotNull);
        expect(host.puts, isEmpty);
      } finally {
        runtime.dispose();
      }
    },
  );

  testWidgets(
    'offline shell renders the cached villas, the villa editor and the street banner',
    timeout: const Timeout(Duration(minutes: 3)),
    (tester) async {
      final host = (await tester.runAsync(_WorldHost.start))!;
      final vault = MemoryVault();
      _CountingRuntime? runtime;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        final active = runtime;
        if (active != null) active.dispose();
      });

      // Online once: learn the own-AI directory, cache self+AI layouts and
      // freeze one presence snapshot. Then relaunch the same vault offline.
      await tester.runAsync(() async {
        final first = _CountingRuntime(localVault: vault);
        await _openAndRefresh(first);
        await first.loadOwnAi();
        await first.offlineWorld!.loadStreet();
        await first.offlineWorld!.presence([_self, _ai, _friend]);
        first.dispose();
        host.online = false;
        final second = _CountingRuntime(localVault: vault);
        await _openAndRefresh(second);
        runtime = second;
      });
      final model = runtime!;
      expect(model.authenticated, isTrue);
      expect(model.online, isFalse);

      // 世界页: the "我的别墅" card is wired to the account cache, and an
      // offline save only moves it to the pending overlay.
      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.pump();
      await tester.tap(find.text('世界'));
      await _pumpFor(tester);
      expect(find.byKey(const Key('world-villa-card')), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('world-villa-style-forest')),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('world-villa-style-forest')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('world-villa-save')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('world-villa-save')));
      await _pumpFor(tester);
      expect(find.byKey(const Key('world-villa-pending')), findsOneWidget);
      expect(model.offlineWorld!.pendingVillaSync, isTrue);
      expect(
        host.puts,
        isEmpty,
        reason: 'offline save must not reach the host',
      );

      // 3D 街区页: the cached self+AI villas go to the page, the offline banner
      // is shown and positions stay the frozen cached snapshot (no friend).
      final surfaces = <_FakeSurface>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Street3DScreen(
            source: model.offlineWorld,
            surfaceBuilder: (context, onCreated) =>
                _FakeSurfaceView(onCreated, () {
                  final surface = _FakeSurface();
                  surfaces.add(surface);
                  return surface;
                }),
          ),
        ),
      );
      await tester.pump();
      final page = surfaces.single;
      page.say('hello', _hello);
      await _pumpFor(tester);

      expect(find.byKey(const Key('street3d-banner')), findsOneWidget);
      expect(find.textContaining('离线：显示本机加密缓存'), findsOneWidget);
      expect(find.textContaining('你的别墅改动待联网同步'), findsOneWidget);
      final layout = page.payloads('layout').single;
      final spaces = layout['spaces'] as List;
      expect(
        [for (final space in spaces) (space as Map)['spaceId']],
        <String>[_self, _ai],
      );
      final presence = page.payloads('presence').single;
      final residents = presence['residents'] as List;
      expect(
        {for (final row in residents) (row as Map)['residentId']},
        <String>{_self, _ai},
        reason: 'the friend position must never come from the cache',
      );
      expect(model.voiceCalls, 0, reason: 'offline world UI stays silent');
    },
  );

  test(
    'runtime home sync is shared with the offline world and reset on logout',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      await _WorldHost.start();
      final vault = MemoryVault();
      final runtime = _CountingRuntime(localVault: vault);
      try {
        await _openAndRefresh(runtime);
        expect(runtime.offlineWorld, isA<Street3DHomeSyncSource>());
        expect(
          (runtime.offlineWorld! as Street3DHomeSyncSource).homeSync,
          same(runtime.homeSync),
          reason: 'the 3D source must see the same runtime home controller',
        );

        // The stream router feeds home:true frames here (not to the street
        // worldSync); revision/pendingClose survive into the interior state.
        routeWorldStreamFrame(
          'world.snapshot',
          {
            'spaceId': _self,
            'epoch': 'ep1',
            'seq': 2,
            'tServer': 1200,
            'full': true,
            'home': true,
            'residents': [
              _presenceJson(residentId: _self, spaceId: _self, x: 1, z: 2),
            ],
            'doors': [
              {'doorId': 'front', 'state': 'open', 'revision': 3},
            ],
          },
          worldSync: runtime.worldSync,
          homeSync: runtime.homeSync,
        );
        expect(runtime.homeSync.stateFor(_self)?.seq, 2);
        expect(runtime.homeSync.stateFor(_self)?.doors.single.revision, 3);
        expect(runtime.worldSync.latest(_self), isNull);

        await runtime.logout();
        expect(runtime.homeSync.state, isNull);
        expect(runtime.homeSync.stateFor(_self), isNull);
      } finally {
        runtime.dispose();
      }
    },
  );
}
