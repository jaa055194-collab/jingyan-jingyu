// Headless Before/After capture for the phase-four ticket
// (phase-android-offline-world-312764eaa557):
//
//   scenario ①  host offline, bottom-nav 「动态」 tab (moments)
//   scenario ②  host offline, 「世界」 page → 「打开 3D 街区」 page
//
// The driver is deliberately written against the *baseline* public API only
// (`WhaleChatApp`, `ClientRuntime`, the synthetic loopback `Fixture`,
// `jingyu_protocol` routes). It therefore compiles unchanged in
// `baseline-main` (Before) and in the ticket branch (After); the only
// difference between the two runs is the application source under test.
//
// It does not reference anything from the ticket's new offline modules, does
// not send real audio, and every payload served here is synthetic.
//
// Usage (from `apps/client_flutter`):
//   flutter test --no-pub evidence/offline_moments_world_capture_test.dart \
//     --dart-define=CAPTURE_MODE=before \
//     --dart-define=CAPTURE_DIR=<absolute output directory> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     --reporter expanded
//
// `CAPTURE_MODE` only prefixes output file names; the flow itself is adaptive:
// it waits for whichever honest state the source under test renders, records
// what it saw in `capture-notes-<mode>.json`, and asserts only that a state was
// reached (never that a specific revision's wording is present).
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../test/runtime_auth_test.dart' show Fixture;

const _selfId = 'alice';
const _friendId = 'bob';
const _ownAiId = 'alice-ai';
const _groupConversation = 'offline-group';
const _directConversation = 'offline-direct';

const _selfText = '离线前写给自己：今天也辛苦了。';
const _selfTextEarlier = '离线前写给自己：散步回来啦。';
const _friendText = '好友阿岚的动态：这条只应出现在在线 feed 里。';
const _offlinePendingText = '离线发布：联网后自动同步。';

const _layoutUpdatedAt = '2026-11-20T00:00:00.000Z';

/// A synthetic loopback host that serves the merged host routes the shell
/// reads: conversations + sync, moments feed, friendships, world layouts and
/// world presence. Flipping [offline] makes every route answer 503 — the
/// ticket's definition of "不连本机宿主".
class _SyntheticHost {
  _SyntheticHost(this.host);

  final Fixture host;
  bool offline = false;
  int momentsLists = 0;
  int layoutGets = 0;
  int presenceGets = 0;
  int friendLists = 0;
  final pageViewIds = <int>[];

  static Future<_SyntheticHost> create() async {
    final fixture = _SyntheticHost(await Fixture.create());
    final h = fixture.host;
    await File('${h.root.path}/settings.json')
        .writeAsString('{"preferences":{"theme":"light","fontScale":1}}');
    h.secure = jsonEncode(h.session());
    h.serve = fixture._serve;
    return fixture;
  }

  Future<void> _reply(
    HttpRequest request,
    Object? body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  static Map<String, Object?> _moment({
    required String id,
    required String authorId,
    required String authorName,
    required String visibility,
    required String text,
    required List<String> topics,
    required int seq,
  }) => {
    'id': id,
    'authorId': authorId,
    'authorName': authorName,
    'visibility': visibility,
    'text': text,
    'topics': topics,
    'seq': seq,
    'createdAt': '2026-11-20T0$seq:00:00.000Z',
    'likeCount': 0,
    'commentCount': 0,
    'likedByMe': false,
  };

  /// Online feed: two own moments plus one friend moment. The friend row must
  /// never reach the offline cache (privacy requirement).
  static final _feed = <String, Object?>{
    'moments': [
      _moment(
        id: 'moment-self-3',
        authorId: _selfId,
        authorName: '小鲸',
        visibility: 'self',
        text: _selfText,
        topics: <String>['日常'],
        seq: 3,
      ),
      _moment(
        id: 'moment-friend-2',
        authorId: _friendId,
        authorName: '阿岚',
        visibility: 'all',
        text: _friendText,
        topics: <String>['旅行'],
        seq: 2,
      ),
      _moment(
        id: 'moment-self-1',
        authorId: _selfId,
        authorName: '小鲸',
        visibility: 'friends',
        text: _selfTextEarlier,
        topics: <String>[],
        seq: 1,
      ),
    ],
    'hasMore': false,
    // The client's strict parser requires this cursor to equal the last row's
    // seq when it is non-null.
    'nextAfterSeq': 1,
  };

  static final _friends = <Object?>[
    {'accountId': _friendId, 'displayName': '阿岚', 'state': 'friends'},
  ];

  static final _ownAis = <Object?>[
    {'accountId': _ownAiId, 'displayName': '小鲸 AI', 'disabled': false},
  ];

  static final _layouts = <String, Map<String, Object?>>{
    _selfId: {
      'spaceId': _selfId,
      'version': 2,
      'style': 'seaside',
      'mainColor': '#4f8fbf',
      'rooms': [
        {
          'roomId': 'room-1',
          'name': '客厅',
          'furniture': [
            {
              'itemId': 'item-sofa',
              'assetId': 'preset:shafa',
              'x': 0.0,
              'y': 0.0,
              'z': -2.0,
              'rotation': 0.0,
            },
            {
              'itemId': 'item-table',
              'assetId': 'preset:zhuozi',
              'x': 1.5,
              'y': 0.0,
              'z': 1.0,
              'rotation': 0.0,
            },
          ],
        },
      ],
      'updatedAt': _layoutUpdatedAt,
    },
    _ownAiId: {
      'spaceId': _ownAiId,
      'version': 1,
      'style': 'modern',
      'mainColor': '#8a7fbf',
      'rooms': [
        {
          'roomId': 'ai-room-1',
          'name': '小屋',
          'furniture': [
            {
              'itemId': 'item-bed',
              'assetId': 'preset:chuang',
              'x': 0.0,
              'y': 0.0,
              'z': 0.0,
              'rotation': 0.0,
            },
          ],
        },
      ],
      'updatedAt': _layoutUpdatedAt,
    },
    _friendId: {
      'spaceId': _friendId,
      'version': 1,
      'style': 'forest',
      'mainColor': '#3f6b4f',
      'rooms': [
        {'roomId': 'friend-room-1', 'name': '好友的客厅', 'furniture': <Object?>[]},
      ],
      'updatedAt': _layoutUpdatedAt,
    },
  };

  static final _presence = <String, Map<String, Object?>>{
    _selfId: {
      'positions': [
        {
          'residentId': _selfId,
          'spaceId': _selfId,
          'position': {'x': 0.0, 'y': 0.0, 'z': -3.0},
          'motion': 'walk',
          'updatedAt': _layoutUpdatedAt,
        },
      ],
    },
    _ownAiId: {
      'positions': [
        {
          'residentId': _ownAiId,
          'spaceId': _ownAiId,
          'position': {'x': 1.0, 'y': 0.0, 'z': 0.0},
          'motion': 'idle',
          'updatedAt': _layoutUpdatedAt,
        },
      ],
    },
    _friendId: {
      'positions': [
        {
          'residentId': _friendId,
          'spaceId': _friendId,
          'position': {'x': -1.0, 'y': 0.0, 'z': 2.0},
          'motion': 'idle',
          'updatedAt': _layoutUpdatedAt,
        },
      ],
    },
  };

  static const _rows = <String, List<Map<String, Object?>>>{
    _groupConversation: [
      {
        'conversationId': _groupConversation,
        'seq': 1,
        'messageId': '$_groupConversation-1',
        'senderId': _friendId,
        'kind': 'text',
        'body': {'text': 'Synthetic conversation row'},
        'sentAt': '2026-11-20T00:00:00Z',
      },
    ],
    _directConversation: <Map<String, Object?>>[],
  };

  Future<void> _serve(HttpRequest request) async {
    final path = request.uri.path;
    if (request.method != 'GET') {
      await request.drain<void>();
      if (offline) return _reply(request, const {}, status: 503);
      // This capture driver is read-only: writes are only present in a broken
      // flow, so answer an explicit client error instead of faking success.
      return _reply(request, const {}, status: 400);
    }
    await request.drain<void>();
    if (offline) return _reply(request, const {}, status: 503);

    if (path == Routes.hostInfo) {
      return _reply(request, {'isHostMachine': false});
    }
    if (path == Routes.conversations) {
      return _reply(request, {
        'conversations': [
          {
            'id': _groupConversation,
            'name': 'Synthetic group',
            'ownerAccountId': _selfId,
          },
        ],
      });
    }
    if (path == Routes.directConversations) {
      return _reply(request, {
        'conversations': [
          {'id': _directConversation, 'name': ''},
        ],
      });
    }
    if (path == Routes.moments) {
      momentsLists += 1;
      return _reply(request, _feed);
    }
    if (path == Routes.friends) {
      friendLists += 1;
      return _reply(request, _friends);
    }
    if (path == Routes.ownAiAccounts) {
      return _reply(request, _ownAis);
    }

    final sync = RegExp(r'^/api/v1/conversations/(.+)/sync$').firstMatch(path);
    if (sync != null) {
      final conversationId = Uri.decodeComponent(sync.group(1)!);
      final after =
          int.tryParse(request.uri.queryParameters['afterSeq'] ?? '') ?? 0;
      final rows = _rows[conversationId] ?? const <Map<String, Object?>>[];
      return _reply(request, {
        'messages': [
          for (final row in rows)
            if ((row['seq']! as int) > after) row,
        ],
        'hasMore': false,
      });
    }

    final layout = RegExp(r'^/api/v1/world/spaces/([^/]+)/layout$')
        .firstMatch(path);
    if (layout != null) {
      layoutGets += 1;
      final spaceId = Uri.decodeComponent(layout.group(1)!);
      final body = _layouts[spaceId];
      if (body == null) return _reply(request, const {}, status: 404);
      return _reply(request, body);
    }

    final presence = RegExp(r'^/api/v1/world/spaces/([^/]+)/presence$')
        .firstMatch(path);
    if (presence != null) {
      presenceGets += 1;
      final spaceId = Uri.decodeComponent(presence.group(1)!);
      return _reply(
        request,
        _presence[spaceId] ?? const {'positions': <Object?>[]},
      );
    }

    return _reply(request, const {}, status: 404);
  }

  Future<void> close() async {
    await host.cleanup();
  }
}

/// Executes [done] after real 25 ms steps and widget frames. The host is real
/// loopback I/O running outside the fake-async test zone, so the capture driver
/// has to alternate real waits with pumps until the UI reaches its state.
Future<void> _waitFor(
  WidgetTester tester,
  bool Function() done, {
  int cycles = 120,
}) async {
  for (var i = 0; i < cycles; i++) {
    if (done()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Future<void> _settleReal(WidgetTester tester, {int cycles = 40}) async {
  for (var i = 0; i < cycles; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
}

int _pngCount = 0;

Future<Map<String, Object?>> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String directory,
  String mode,
  String name,
) async {
  expect(tester.takeException(), isNull, reason: 'no exception before $name');
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await painter.toImage();
    try {
      expect((image.width, image.height), (412, 915));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final bytes = png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  final file = File('$directory/$mode-$name.png')..writeAsBytesSync(bytes);
  _pngCount += 1;
  return {
    'file': file.path,
    'bytes': bytes.length,
    'sha256': sha256.convert(bytes).toString(),
  };
}

Map<String, Object?> _probe(WidgetTester tester) => {
  'momentsFeed': tester.any(find.byKey(const Key('moments-feed'))),
  'momentsUnbound': tester.any(find.byKey(const Key('moments-unbound'))),
  'momentsUnavailable': tester.any(
    find.byKey(const Key('moments-unavailable')),
  ),
  'offlineCacheBanner': tester.any(find.textContaining('本机加密缓存')),
  'pendingSyncLabel': tester.any(find.textContaining('待同步')),
  'showsOwnText': tester.any(find.textContaining('今天也辛苦了')),
  'showsEarlierOwnText': tester.any(find.textContaining('散步回来啦')),
  'showsFriendText': tester.any(find.textContaining('阿岚的动态')),
  'street3dProblem': tester.any(find.byKey(const Key('street3d-problem'))),
  'street3dBanner': tester.any(find.byKey(const Key('street3d-banner'))),
  'street3dLoading': tester.any(find.byKey(const Key('street3d-loading'))),
  'worldVillaCard': tester.any(find.textContaining('我的别墅')),
};

/// Reads the account snapshot the runtime writes and summarizes which offline
/// sections/markers reached disk. This is recorded as capture evidence (the
/// privacy probe has the strict assertions); after the merge the driver also
/// checks the After-only expectations below.
Future<Map<String, Object?>> _storageNotes(
  WidgetTester tester,
  ClientRuntime runtime,
) async {
  final storage = runtime.storageFile;
  if (storage == null) return <String, Object?>{'available': false};
  // Real file IO must run in the real event loop; awaiting it in the widget
  // test's fake-async zone would never complete.
  final text = await tester.runAsync(() async {
    if (!await storage.file.exists()) return null;
    return storage.file.readAsString();
  });
  if (text == null) return <String, Object?>{'available': false};
  return <String, Object?>{
    'available': true,
    'bytes': text.length,
    'hasMomentsSection': text.contains('moments.offline.v1'),
    'hasWorldSection': text.contains('world.cache.v1'),
    'hasSelfMoment': text.contains('今天也辛苦了'),
    'hasFriendMoment': text.contains('阿岚的动态'),
    'hasSelfSpace': text.contains('"alice"'),
    'hasOwnAiSpace': text.contains('alice-ai'),
    'hasFriendSpace': text.contains('friend-room-1'),
    'hasOwnAiDirectory': text.contains('ownAiAccounts'),
  };
}

/// Simulates the embedded 3D page saying hello and ready so the street screen
/// leaves its loading state and asks for the layout/presence envelopes. On the
/// baseline offline run no platform view exists; this is a no-op then.
Future<void> _speakPage(WidgetTester tester, _SyntheticHost fixture) async {
  if (fixture.pageViewIds.isEmpty) return;
  final id = fixture.pageViewIds.last;
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  Future<void> fromView(String method, Object? arguments) =>
      messenger.handlePlatformMessage(
        'jingyu/street3d_view_$id',
        codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );
  await tester.runAsync(() async {
    await fromView(
      'message',
      jsonEncode({
        'v': 1,
        'type': 'hello',
        'id': 'page-hello',
        'payload': {
          'v': '1.0',
          'caps': ['tap', 'camera', 'stats', 'focus', 'theme'],
          'limits': {
            'maxSpaces': 12,
            'maxResidents': 8,
            'maxResidentsPerMessage': 32,
          },
          'renderer': {'three': 'r160', 'webgl': 2},
        },
      }),
    );
    await fromView(
      'message',
      jsonEncode({
        'v': 1,
        'type': 'ready',
        'id': 'page-ready',
        'payload': {'restored': false, 'spaces': 1, 'residents': 1},
      }),
    );
  });
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const mode = String.fromEnvironment('CAPTURE_MODE');
  const directory = String.fromEnvironment('CAPTURE_DIR');
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  /// Registers the deterministic evidence fonts so Chinese text renders instead
  /// of tofu in both worktrees.
  Future<void> loadFonts() async {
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
  }

  /// The host runs behind a single-renderer loopback view; every write in the
  /// 3D page goes through a mock method channel. The texture itself is a blank
  /// placeholder in a widget test — the evidence target is the Flutter chrome
  /// (offline banner / honest problem state), not the WebGL canvas.
  void installPlatformViewMock(List<int> createdViewIds) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      final arguments = call.arguments;
      if (call.method == 'create' && arguments is Map) {
        final id = arguments['id'];
        if (id is int) {
          createdViewIds.add(id);
          messenger.setMockMethodCallHandler(
            MethodChannel('jingyu/street3d_view_$id'),
            (call) async => null,
          );
        }
        return 0; // The texture id.
      }
      if (call.method == 'resize' && arguments is Map) {
        return {'width': arguments['width'], 'height': arguments['height']};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      for (final id in createdViewIds) {
        messenger.setMockMethodCallHandler(
          MethodChannel('jingyu/street3d_view_$id'),
          null,
        );
      }
    });
  }

  void requireEnvironment() {
    expect(mode, anyOf('before', 'after'));
    expect(directory, isNotEmpty);
    expect(File(cjk).existsSync(), isTrue, reason: 'CJK font: $cjk');
    expect(File(icons).existsSync(), isTrue, reason: 'icon font: $icons');
    Directory(directory).createSync(recursive: true);
  }

  Future<ClientRuntime> bootOfflineRuntime(WidgetTester tester) async {
    late ClientRuntime runtime;
    await tester.runAsync(() async {
      runtime = ClientRuntime();
      await runtime.initialize();
      runtime.reconnect?.cancel();
      await runtime.refreshConversations();
    });
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isFalse, reason: 'host answers 503');
    return runtime;
  }

  Future<ClientRuntime> bootOnlineRuntime(WidgetTester tester) async {
    late ClientRuntime runtime;
    await tester.runAsync(() async {
      runtime = ClientRuntime();
      await runtime.initialize();
      runtime.reconnect?.cancel();
      await runtime.refreshConversations();
    });
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isTrue);
    return runtime;
  }

  testWidgets(
    'capture 动态 tab while the host is offline (same driver for before/after)',
    (tester) async {
      requireEnvironment();
      await loadFonts();
      final notes = <String, Object?>{'mode': mode, 'scenario': 'moments'};
      final boundary = GlobalKey();
      final fixture = (await tester.runAsync(_SyntheticHost.create))!;
      final createdViews = fixture.pageViewIds;
      installPlatformViewMock(createdViews);
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        // ---- online pass: populate the account's local cache through the
        // real shell, exactly like a device that was online once. -------------
        final online = await bootOnlineRuntime(tester);
        try {
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: WhaleChatApp(model: online),
            ),
          );
          await _waitFor(tester, () => tester.any(find.text('动态')));
          await tester.tap(find.text('动态'));
          await _waitFor(
            tester,
            () =>
                tester.any(find.byKey(const Key('moments-feed'))) ||
                tester.any(find.byKey(const Key('moments-unbound'))),
          );
          notes['onlineMomentsLists'] = fixture.momentsLists;
          notes['onlineFeedVisible'] = tester.any(
            find.byKey(const Key('moments-feed')),
          );
          await _settleReal(tester, cycles: 16);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            online.dispose();
          });
        }

        // ---- offline pass ---------------------------------------------------
        fixture.offline = true;
        final offline = await bootOfflineRuntime(tester);
        notes['storage'] = await _storageNotes(tester, offline);
        try {
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: WhaleChatApp(model: offline),
            ),
          );
          await _waitFor(tester, () => tester.any(find.text('动态')));
          await tester.tap(find.text('动态'));
          await _waitFor(
            tester,
            () =>
                tester.any(find.byKey(const Key('moments-feed'))) ||
                tester.any(find.byKey(const Key('moments-unbound'))) ||
                tester.any(find.byKey(const Key('moments-unavailable'))) ||
                tester.any(find.byKey(const Key('moments-failed'))),
          );
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 300));
          final feedState = _probe(tester);
          notes['moments'] = feedState;
          expect(
            feedState['momentsFeed'] == true ||
                feedState['momentsUnbound'] == true ||
                feedState['momentsUnavailable'] == true,
            isTrue,
            reason: 'moments tab must reach an honest state: $feedState',
          );
          notes['capture-moments'] = await _capture(
            tester,
            boundary,
            directory,
            mode,
            'moments',
          );

          // The shell reads the repository's offline/pending props at build
          // time. A real app rebuilds the shell on the next runtime
          // notification (the 15 s reconnect retry, an explicit refresh, …);
          // a public no-op notification reproduces that rebuild deterministically
          // so the captured state matches what a user sees on a live device
          // within one retry interval. If it still does not show the banner,
          // fall back to the tab-away/back rebuild a user can always perform.
          final firstEntryBanner = feedState['offlineCacheBanner'] == true;
          var momentsRebuilt = false;
          if (mode == 'after' &&
              feedState['momentsFeed'] == true &&
              !firstEntryBanner) {
            offline.clearError();
            await tester.pump(const Duration(milliseconds: 200));
            final afterNotify = _probe(tester);
            notes['momentsAfterNotify'] = afterNotify;
            if (afterNotify['offlineCacheBanner'] == true) {
              momentsRebuilt = true;
              notes['capture-moments-rebuilt'] = await _capture(
                tester,
                boundary,
                directory,
                mode,
                'moments-rebuilt',
              );
            } else {
              await tester.tap(find.text('世界'));
              await tester.pump(const Duration(milliseconds: 200));
              await tester.tap(find.text('动态'));
              await _waitFor(
                tester,
                () => tester.any(find.byKey(const Key('moments-feed'))),
              );
              await tester.pump(const Duration(milliseconds: 300));
              momentsRebuilt = true;
              final reentered = _probe(tester);
              notes['momentsReentered'] = reentered;
              notes['capture-moments-reentered'] = await _capture(
                tester,
                boundary,
                directory,
                mode,
                'moments-reentered',
              );
            }
          }

          // Offline publish is only reachable when the source renders the local
          // feed with a local publish callback. On the baseline the button can
          // exist while the feed load failed (the connection is not null), but
          // a submit would require a host receipt, so this branch must not run
          // unless a local/offline feed was actually rendered.
          final localFeed =
              feedState['momentsFeed'] == true ||
              feedState['offlineCacheBanner'] == true;
          if (localFeed &&
              tester.any(find.byKey(const Key('moments-open-compose')))) {
            await tester.tap(find.byKey(const Key('moments-open-compose')));
            await tester.pump(const Duration(milliseconds: 300));
            await tester.enterText(
              find.byKey(const Key('moments-compose-text')),
              _offlinePendingText,
            );
            await tester.ensureVisible(
              find.byKey(const Key('moments-compose-submit')),
            );
            await tester.pump(const Duration(milliseconds: 200));
            await tester.tap(find.byKey(const Key('moments-compose-submit')));
            await _waitFor(
              tester,
              () => tester.any(find.textContaining('待同步')),
              cycles: 60,
            );
            await tester.pump(const Duration(milliseconds: 300));
            // Rebuild the shell once more so the banner reflects pendingCount
            // (same public no-op notification as above).
            offline.clearError();
            await tester.pump(const Duration(milliseconds: 300));
            notes['momentsAfterPublish'] = _probe(tester);
            notes['momentsAfterPublishStorage'] = await _storageNotes(
              tester,
              offline,
            );
            notes['capture-moments-pending'] = await _capture(
              tester,
              boundary,
              directory,
              mode,
              'moments-pending',
            );
          } else {
            notes['publishSkipped'] = 'no moments-open-compose button';
          }
          if (momentsRebuilt) notes['momentsRebuiltForBanner'] = true;
          if (mode == 'after') {
            final stored = notes['storage']! as Map<String, Object?>;
            expect(
              stored['hasMomentsSection'],
              isTrue,
              reason: 'After: moments offline section missing: $stored',
            );
            expect(
              stored['hasSelfMoment'],
              isTrue,
              reason: 'After: own moment not cached: $stored',
            );
            expect(
              stored['hasFriendMoment'],
              isFalse,
              reason: 'After: friend moment leaked to disk: $stored',
            );
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            offline.dispose();
          });
        }
      } finally {
        await tester.runAsync(fixture.close);
        notes['pngWritten'] = _pngCount;
        File(
          '$directory/capture-notes-$mode-moments.json',
        ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(notes));
      }
    },
  );

  testWidgets(
    'capture world page and 3D street while the host is offline (same driver)',
    (tester) async {
      requireEnvironment();
      await loadFonts();
      final notes = <String, Object?>{'mode': mode, 'scenario': 'world'};
      final boundary = GlobalKey();
      final fixture = (await tester.runAsync(_SyntheticHost.create))!;
      installPlatformViewMock(fixture.pageViewIds);
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      try {
        // ---- online pass: read the street once so the account cache holds the
        // signed-in account's (and its own AIs') villa layouts and presence. --
        final online = await bootOnlineRuntime(tester);
        // Headless/Windows auto-refresh does not fetch the own-AI directory.
        // Do the same explicit public read a user does on the "我的 AI" surface,
        // so the account snapshot knows its AIs and the offline cache may hold
        // their villas (baseline compiles and behaves the same: in-memory only).
        await tester.runAsync(online.loadOwnAi);
        notes['onlineOwnAiCount'] = online.ownAiAccounts.length;
        expect(
          online.ownAiAccounts,
          isNotEmpty,
          reason: 'own AI directory read',
        );
        try {
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: WhaleChatApp(model: online),
            ),
          );
          await _waitFor(tester, () => tester.any(find.text('世界')));
          await tester.tap(find.text('世界'));
          await _waitFor(
            tester,
            () => tester.any(find.byKey(const Key('world-open-street3d'))),
          );
          // A widget test always reports `TargetPlatform.android` (see Flutter's
          // `defaultTargetPlatform` docs), so `openStreet3D` picks the Android
          // surface builder here exactly like the Android app does.
          await tester.ensureVisible(
            find.byKey(const Key('world-open-street3d')),
          );
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find.byKey(const Key('world-open-street3d')));
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pump(const Duration(milliseconds: 100));
          await _waitFor(tester, () => fixture.pageViewIds.isNotEmpty);
          await _speakPage(tester, fixture);
          await _settleReal(tester, cycles: 64);
          notes['onlineLayoutGets'] = fixture.layoutGets;
          notes['onlinePresenceGets'] = fixture.presenceGets;
          notes['onlineFriendLists'] = fixture.friendLists;
          await tester.pageBack();
          await _settleReal(tester, cycles: 8);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            online.dispose();
          });
        }

        // ---- offline pass ---------------------------------------------------
        fixture.offline = true;
        final offline = await bootOfflineRuntime(tester);
        notes['storage'] = await _storageNotes(tester, offline);
        notes['offlineOwnAiCount'] = offline.ownAiAccounts.length;
        try {
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: WhaleChatApp(model: offline),
            ),
          );
          await _waitFor(tester, () => tester.any(find.text('世界')));
          await tester.tap(find.text('世界'));
          await _waitFor(
            tester,
            () => tester.any(find.byKey(const Key('world-open-street3d'))),
          );
          await tester.pump(const Duration(milliseconds: 300));
          notes['world'] = _probe(tester);
          notes['capture-world'] = await _capture(
            tester,
            boundary,
            directory,
            mode,
            'world',
          );

          await tester.ensureVisible(
            find.byKey(const Key('world-open-street3d')),
          );
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find.byKey(const Key('world-open-street3d')));
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pump(const Duration(milliseconds: 100));
          await _waitFor(
            tester,
            () =>
                tester.any(find.byKey(const Key('street3d-problem'))) ||
                tester.any(find.byKey(const Key('street3d-loading'))) ||
                tester.any(find.byKey(const Key('street3d-banner'))),
          );
          await _waitFor(
            tester,
            () => fixture.pageViewIds.isNotEmpty,
            cycles: 40,
          );
          await _speakPage(tester, fixture);
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 300));
          await _settleReal(tester, cycles: 12);
          final streetState = _probe(tester);
          notes['street3d'] = streetState;
          expect(
            streetState['street3dProblem'] == true ||
                streetState['street3dBanner'] == true ||
                streetState['street3dLoading'] == true,
            isTrue,
            reason: 'street page must reach an honest state: $streetState',
          );
          notes['capture-street3d'] = await _capture(
            tester,
            boundary,
            directory,
            mode,
            'street3d',
          );
          if (mode == 'after') {
            // Back to the world page after the street read: the source now
            // knows the cached own villa. The shell reads `cachedOwnVilla` at
            // build time, so trigger the same public no-op rebuild as a live
            // runtime notification would, then bring the villa card into view.
            await tester.pageBack();
            await tester.pumpAndSettle(const Duration(milliseconds: 100));
            offline.clearError();
            await tester.pump(const Duration(milliseconds: 300));
            await tester.ensureVisible(
              find.byKey(const Key('world-villa-card')),
            );
            await tester.pump(const Duration(milliseconds: 300));
            notes['worldAfterStreet'] = _probe(tester);
            notes['capture-world-warm'] = await _capture(
              tester,
              boundary,
              directory,
              mode,
              'world-warm',
            );

            // Offline own-villa edit: pick another style and save it locally.
            // Nothing is sent while the host answers 503; the card must show
            // the pending-sync state for the cached edit.
            await tester.ensureVisible(
              find.byKey(const Key('world-villa-style-forest')),
            );
            await tester.pump(const Duration(milliseconds: 200));
            await tester.tap(find.byKey(const Key('world-villa-style-forest')));
            await tester.pump(const Duration(milliseconds: 200));
            await tester.ensureVisible(
              find.byKey(const Key('world-villa-save')),
            );
            await tester.pump(const Duration(milliseconds: 200));
            await tester.tap(find.byKey(const Key('world-villa-save')));
            await _waitFor(
              tester,
              () => tester.any(find.textContaining('已保存到本机')),
            );
            offline.clearError();
            await tester.pump(const Duration(milliseconds: 300));
            notes['worldVillaEditState'] = {
              'pendingText': tester.any(find.textContaining('待联网同步')),
              'savedFeedback': tester.any(find.textContaining('已保存到本机')),
            };
            final editState =
                notes['worldVillaEditState']! as Map<String, Object?>;
            expect(
              editState['pendingText'],
              isTrue,
              reason: 'After: offline villa edit must be marked pending',
            );
            notes['capture-world-villa-pending'] = await _capture(
              tester,
              boundary,
              directory,
              mode,
              'world-villa-pending',
            );
          }
          if (mode == 'after') {
            final stored = notes['storage']! as Map<String, Object?>;
            expect(
              stored['hasWorldSection'],
              isTrue,
              reason: 'After: world offline section missing: $stored',
            );
            expect(
              stored['hasOwnAiSpace'],
              isTrue,
              reason: 'After: own-AI villa not cached: $stored',
            );
            expect(
              stored['hasFriendSpace'],
              isFalse,
              reason: 'After: friend villa leaked to disk: $stored',
            );
            expect(
              offline.ownAiAccounts,
              isNotEmpty,
              reason: 'After: own-AI directory not restored offline',
            );
            final worldProbe = notes['world']! as Map<String, Object?>;
            expect(
              worldProbe['worldVillaCard'],
              isTrue,
              reason: 'After: world page villa card missing: $worldProbe',
            );
            expect(
              streetState['street3dBanner'],
              isTrue,
              reason: 'After: offline street banner missing: $streetState',
            );
            expect(
              streetState['street3dProblem'],
              isFalse,
              reason:
                  'After: cached street should not be a problem: $streetState',
            );
          } else {
            expect(
              streetState['street3dProblem'],
              isTrue,
              reason:
                  'Before: offline street must be an honest problem: $streetState',
            );
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            offline.dispose();
          });
        }
      } finally {
        await tester.runAsync(fixture.close);
        notes['pngWritten'] = _pngCount;
        File(
          '$directory/capture-notes-$mode-world.json',
        ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(notes));
      }
    },
  );
}
