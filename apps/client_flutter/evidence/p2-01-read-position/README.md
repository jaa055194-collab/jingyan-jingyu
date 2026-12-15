# P2-01 已读位置多端一致：Before/After UI 证据

本目录是 P2-01（FR-14「已读按设备维度取最大值；设备间未读一致」）的真实 Flutter widget 渲染截图。
它们是 headless `flutter test` + `RenderRepaintBoundary.toImage()` 的产物（真实 `ClientRuntime` + 真实
`ConversationList` + loopback 假宿主），不是模拟器/真机截图，也不证明真实宿主或真实双设备联调。

## 1. 修订与范围

| 项 | 值 |
|---|---|
| Before | 基线 main `64c2bcc116cda9a3aaacdcf2a2165422d69ccde0`，独立 detached 工作树 `wt-base`（渲染后临时驱动与产物已删除，`git status --porcelain` 为空，受跟踪文件零改动） |
| After | 分支 `agent/readpos/fix-audit-p2-c26d5883996d`，渲染时 HEAD = `727c107f`（`969f4667` P2-01 主体 + `727c107f` 回执串行链跨 zone 修复） |
| 渲染环境 | Windows，Flutter 3.50.0 / Dart 3.14.0，2026-12-15 13:4x（Asia/Shanghai） |
| 仓库改动 | 只新增本目录；截图驱动为临时文件，渲染后删除，未提交（源码见 §7） |
| 远端 | 未 push、未开 PR、未改远端 |

## 2. 固定条件（两棵树完全一致）

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| DPR | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（`MaterialApp` + `Scaffold`，`debugShowCheckedModeBanner: false`） |
| 字体 | `C:/Windows/Fonts/msyh.ttc` 载入为 `CaptureCJK`（同时替换 Ahem/Roboto），图标 `build/unit_test_assets/fonts/MaterialIcons-Regular.otf` |
| 渲染对象 | `ConversationList(model: runtime, onSelected: (_) {})`，外层 `ListenableBuilder(listenable: runtime)` + `RepaintBoundary` |
| 宿主 | loopback `HttpServer`（127.0.0.1），会话列表 / 差集 / ACK / 事件流握手 |
| B 端 | 真实 `ClientRuntime`，会话 `alice` / 设备 `phone`；不打开任何会话（`selectedConversationId == null`） |
| A 端 | 同一 loopback 宿主上的真实 HTTP ACK：`POST /api/v1/conversations/unread-group/ack`，头 `x-test-device: peer-device`，body `{"seq": 2}` |
| 收敛路径 | A ACK 后 B 走普通 `runtime.refreshConversations()`（差集响应带 `accountReadSeq`）。实时 `message.read` 事件路径由 `test/runtime_read_state_test.dart` 单测覆盖，不在本截图内 |

## 3. 数据（两棵树完全一致）

| 会话 | 名称 | 消息 | 初始未读 |
|---|---|---|---|
| `unread-group` | 周末出游群 | 3 条 `friend` 消息（seq 1–3，2026-12-15T04:00/04:01/04:02Z） | 3 |
| `quiet-group` | 家人群 | 1 条本人（`alice`）消息（seq 1，2026-12-15T02:30Z） | 0（对照） |
| `synced-only-group` | 通知群 | 2 条 `friend` 消息（seq 1–2，2026-12-15T03:00/03:05Z），没有任何设备读过 | 2（验证「仅同步未打开的对话仍显示未读」） |

宿主在差集响应中仅当查询带 `readState=1` 时返回 `accountReadSeq`（账号+会话合并已读上界）；A 的 ACK 在宿主上
把 `peer-device` 的设备游标与账号合并上界推进到 2。

## 4. 实际执行的命令

After（分支工作树 `wt-readpos`，产物直接写入本目录）：

```powershell
cd wt-readpos/apps/client_flutter
flutter test --no-pub -r expanded test/read_position_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/p2-01-read-position `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

Before（基线工作树 `wt-base`，同一驱动文件先复制到 `wt-base/apps/client_flutter/test/`，渲染后把
`before/*.png` 复制到本目录，再删除 `wt-base` 中的驱动与 `evidence/p2-01-read-position`）：

```powershell
Copy-Item wt-readpos/apps/client_flutter/test/read_position_evidence_capture_test.dart `
  wt-base/apps/client_flutter/test/read_position_evidence_capture_test.dart -Force
cd wt-base/apps/client_flutter
flutter test --no-pub -r expanded test/read_position_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=evidence/p2-01-read-position `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

驱动会在渲染前断言初始未读 3/0/2；A 读之后断言 `CAPTURE_MODE=after` 为 1、`before` 为 3（基线不会收敛）。
未改任何 UI 源码、未改 `apps/host` / 协议 / 内核；截图夹具所需的额外路由都写在驱动内。

## 5. 图像说明与 SHA-256

| 文件 | 树 | 场景 | 画面 | 字节 | SHA-256 |
|---|---|---|---|---:|---|
| `before/before-a-read.png` | 基线 64c2bcc1 | A 读之前 | 周末出游群 徽标 **3**、家人群 无、通知群 徽标 **2** | 21552 | `0c6ec860e4684f4e550a323d6f5c5c470153bad8abb065a3f63541666ee5ea74` |
| `before/after-a-read.png` | 基线 64c2bcc1 | A 读之后 + B 刷新 | 仍为 **3** / 无 / **2**（基线不请求也不使用账号合并读位点，问题复现） | 21552 | `0c6ec860e4684f4e550a323d6f5c5c470153bad8abb065a3f63541666ee5ea74` |
| `after/before-a-read.png` | 分支 727c107f | A 读之前 | **3** / 无 / **2**，与基线两张图逐字节相同（同一场景/数据未变） | 21552 | `0c6ec860e4684f4e550a323d6f5c5c470153bad8abb065a3f63541666ee5ea74` |
| `after/after-a-read.png` | 分支 727c107f | A 读之后 + B 刷新 | 周末出游群 徽标 **1**（账号合并读位点收敛）、家人群 无、通知群 **2**（仅同步仍显示未读） | 21426 | `cb6b068319a8048f98a6dbfc6c5691bac23112fe7bf0a13e2e04b81f1051c90c` |

可见变化仅为会话列表未读徽标数字（以及未读行标题的加粗状态）；布局、文案、配色未变。
渲染时徽标数字、标题与时间（12:02 / 10:30 / 11:05，本机时区）均清晰可读，已用 `read_image` 逐张自检。

## 6. 局限

- headless widget 渲染：没有 Android 模拟器/真机、通知栏、系统徽标、真实宿主与真实多设备网络。
- A 端是同一 loopback 宿主上的真实 HTTP ACK（`x-test-device`），不是第二个真实 `ClientRuntime`：
  `Fixture` 的全局 `MethodChannel('jingyu/platform')` mock 使同一进程无法简单并行跑两个真实 runtime。
- B 端收敛走刷新/差集路径；实时 `message.read` 事件与失败回执补送由 `test/runtime_read_state_test.dart`、
  `packages/jingyu_client_kit/test/shell_read_state_test.dart` 单测覆盖，本截图不包含断网/重连/重启。
- 会话行副标题为空：宿主会话列表载荷没有 `preview` 字段（`conversation_mapping.dart` 不伪造）。
- 未跑全量测试套件；分支提交与定向测试结果见 `verify/P2-01.md`。
- 截图驱动是临时文件，渲染后已删除、未入库；复现需按下文源码重建。

## 7. 临时驱动源码（渲染时使用的完整内容）

```dart
/// P2-01 UI Before/After evidence capture (temporary harness, not a normal test).
///
/// Renders the real [ConversationList] from a real [ClientRuntime] against a
/// loopback host. Device B starts with:
///  * `周末出游群` (`unread-group`): 3 incoming messages, unread 3;
///  * `家人群` (`quiet-group`): 1 own message, unread 0 (control);
///  * `通知群` (`synced-only-group`): 2 incoming messages, no device has read
///    them, unread 2 (sync alone must not mark them read).
///
/// Then device A posts a real HTTP ACK for `unread-group` seq 2. On this branch
/// B's normal refresh applies the account merged read position and the badge
/// becomes 1 (the other groups keep 2/0). On baseline main `64c2bcc1` the badge
/// stays 3 and `accountReadSeq` is never sent.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub test/read_position_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=evidence/p2-01-read-position \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
///     --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _channel = MethodChannel('jingyu/platform');
const _captureFontFamily = 'CaptureCJK';

const _unreadGroup = 'unread-group';
const _quietGroup = 'quiet-group';
const _syncedOnlyGroup = 'synced-only-group';

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

ThemeData _captureTheme() {
  final ThemeData theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
    dialogTheme: theme.dialogTheme.copyWith(
      titleTextStyle: theme.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
      contentTextStyle: theme.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final bool canRun =
      _mode.isNotEmpty &&
      _directory.isNotEmpty &&
      _cjk.isNotEmpty &&
      _icons.isNotEmpty &&
      File(_cjk).existsSync() &&
      File(_icons).existsSync();
  if (!canRun) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  testWidgets('capture P2-01 read position: $_mode', (tester) async {
    await _capture(tester);
  });
}

Future<void> _capture(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final runtime = ClientRuntime();
  final boundary = GlobalKey();
  addTearDown(runtime.dispose);
  late final _ReadHost host;
  void step(String label) => print('capture p2-01/$_mode: $label');

  await tester.runAsync(() async {
    step('host start');
    host = await _ReadHost.start();
    step('initialize');
    await runtime.initialize();
    runtime.reconnect?.cancel();
    final DateTime onlineDeadline = DateTime.now().add(
      const Duration(seconds: 20),
    );
    while (!runtime.online && DateTime.now().isBefore(onlineDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    step('refresh');
    await runtime.refreshConversations();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await runtime.refreshConversations();
    step('runtime ready (error=${runtime.error})');
  });
  expect(runtime.authenticated, isTrue, reason: '${runtime.error}');
  expect(runtime.online, isTrue, reason: '${runtime.error}');

  int unreadOf(String id) => runtime.conversations
      .firstWhere((conversation) => conversation.id == id)
      .unread;
  expect(unreadOf(_unreadGroup), 3, reason: '初始未读必须为 3');
  expect(unreadOf(_syncedOnlyGroup), 2, reason: '仅同步未打开的会话仍显示未读');
  expect(unreadOf(_quietGroup), 0);

  await _pumpApp(tester, runtime, boundary);
  await _settle(tester);
  await _writeCapture(tester, boundary, 'before-a-read.png');

  // Device A reads the first two messages via a real HTTP ACK on the same host.
  // Device B then takes its ordinary foreground/periodic refresh path; the live
  // `message.read` event path is covered by runtime_read_state_test.dart.
  step('device A ack');
  await tester.runAsync(() async {
    await host.ackAs('peer-device', _unreadGroup, 2);
    step('device B refresh');
    await runtime.refreshConversations();
  });
  final int expectedUnread = _mode == 'after' ? 1 : 3;
  final DateTime convergeDeadline = DateTime.now().add(
    const Duration(seconds: 10),
  );
  while (unreadOf(_unreadGroup) != expectedUnread &&
      DateTime.now().isBefore(convergeDeadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  expect(
    unreadOf(_unreadGroup),
    expectedUnread,
    reason: _mode == 'after'
        ? 'A 读后 B 端未读应通过账号合并读位点收敛为 1'
        : '基线不应用账号合并读位点，A 读后仍为 3',
  );
  expect(unreadOf(_syncedOnlyGroup), 2, reason: '仅同步未打开的会话仍显示未读');
  expect(unreadOf(_quietGroup), 0);

  runtime.notifyListeners();
  await _settle(tester);
  await _writeCapture(tester, boundary, 'after-a-read.png');

  step('written');
  await tester.pumpWidget(const SizedBox.shrink());
  runtime.dispose();
  step('closing host');
  await tester.runAsync(host.close);
  step('closed');
  expect(tester.takeException(), isNull);
}

Future<void> _pumpApp(
  WidgetTester tester,
  ClientRuntime runtime,
  GlobalKey boundary,
) async {
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _captureTheme(),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: runtime,
            builder: (_, _) =>
                ConversationList(model: runtime, onSelected: (_) {}),
          ),
        ),
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _writeCapture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390.0, 844.0));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/$name');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
  debugPrint('capture p2-01/$_mode: wrote ${file.path}');
}

Map<String, Object?> _message(
  String conversation,
  int seq,
  String sender,
  String text,
  String sentAt,
) => {
  'conversationId': conversation,
  'seq': seq,
  'messageId': '$conversation-$seq',
  'senderId': sender,
  'kind': 'text',
  'body': {'text': text},
  'sentAt': sentAt,
};

/// Loopback host: three groups and their sync pages, per-device ACKs, the
/// merged account read position, and an event-stream handshake. Another device
/// is driven with a real HTTP ACK carrying `x-test-device`.
class _ReadHost {
  _ReadHost(this.root, this.server);
  final Directory root;
  final HttpServer server;
  final List<WebSocket> _sockets = <WebSocket>[];
  final Map<String, List<Map<String, Object?>>> pages = {
    _unreadGroup: [
      _message(
        _unreadGroup,
        1,
        'friend',
        '周六上午九点在地铁口集合。',
        '2026-12-15T04:00:00Z',
      ),
      _message(
        _unreadGroup,
        2,
        'friend',
        '记得带上野餐垫和防晒。',
        '2026-12-15T04:01:00Z',
      ),
      _message(
        _unreadGroup,
        3,
        'friend',
        '我订了四人份的午餐。',
        '2026-12-15T04:02:00Z',
      ),
    ],
    _quietGroup: [
      _message(
        _quietGroup,
        1,
        'alice',
        '晚上回家吃饭。',
        '2026-12-15T02:30:00Z',
      ),
    ],
    _syncedOnlyGroup: [
      _message(
        _syncedOnlyGroup,
        1,
        'friend',
        '本周值班表已更新。',
        '2026-12-15T03:00:00Z',
      ),
      _message(
        _syncedOnlyGroup,
        2,
        'friend',
        '请周五前确认。',
        '2026-12-15T03:05:00Z',
      ),
    ],
  };
  final Map<String, int> accountRead = {};
  final Map<String, int> deviceRead = {};
  String? secure;

  String get origin => 'http://127.0.0.1:${server.port}';

  static Future<_ReadHost> start() async {
    final host = _ReadHost(
      await Directory.systemTemp.createTemp('jingyu-p2-01-capture-'),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return <String, Object?>{};
            case 'getDataDirectory':
              return host.root.path;
            case 'readSession':
              return host.secure;
            case 'hasPin':
              return false;
            case 'storeSession':
              host.secure = (call.arguments as Map)['json'] as String;
              return null;
            case 'clearSession':
              host.secure = null;
              return null;
            default:
              return null;
          }
        });
    host.secure = jsonEncode({
      'host': host.origin,
      'accountId': 'alice',
      'deviceId': 'phone',
      'accessToken': 'access',
      'refreshToken': 'refresh',
      'onboarded': true,
    });
    host.server.listen(host.serve);
    return host;
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
    await server.close(force: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // A snapshot write of the disposed runtime can still hold the directory.
    }
  }

  Future<void> reply(
    HttpRequest request,
    Object? body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  /// Drives the other device: a real ACK against the same loopback host.
  Future<void> ackAs(String device, String conversation, int seq) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('$origin/api/v1/conversations/$conversation/ack'),
      );
      request.headers.set('x-test-device', device);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'seq': seq}));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 200);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((Object? raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        if (frame['type'] == 'hello') {
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 15),
                serverTime: DateTime.utc(2026, 12, 15),
                hostVersion: 'capture',
              ),
            ),
          );
        }
      });
      return;
    }
    final String path = request.uri.path;
    print('capture host: ${request.method} $path');
    if (request.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      if (path.endsWith('/ack')) {
        final conversation = path.split('/')[4];
        final seq = (body as Map)['seq'] as int;
        final device = request.headers.value('x-test-device') ?? 'phone';
        final head = pages[conversation]?.length ?? 0;
        final clamped = seq < 0 ? 0 : (seq > head ? head : seq);
        final previousDevice = deviceRead[device] ?? 0;
        final nextDevice = clamped > previousDevice ? clamped : previousDevice;
        deviceRead[device] = nextDevice;
        final previousAccount = accountRead[conversation] ?? 0;
        if (nextDevice > previousAccount) {
          accountRead[conversation] = nextDevice;
        }
        return reply(request, {'acknowledgedSeq': seq});
      }
      return reply(request, {'error': 'not_found'}, status: 404);
    }
    await request.drain<void>();
    switch (path) {
      case Routes.hostInfo:
        return reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return reply(request, {
          'conversations': [
            {'id': _unreadGroup, 'name': '周末出游群'},
            {'id': _quietGroup, 'name': '家人群'},
            {'id': _syncedOnlyGroup, 'name': '通知群'},
          ],
        });
      case Routes.directConversations:
        return reply(request, {'conversations': <Object?>[]});
    }
    if (path.startsWith('/api/v1/conversations/') && path.endsWith('/sync')) {
      final conversation = path.split('/')[4];
      final query = request.uri.queryParameters;
      final after = int.parse(query['afterSeq'] ?? '0');
      final rows = pages[conversation] ?? const <Map<String, Object?>>[];
      return reply(request, {
        'messages': [
          for (final row in rows)
            if ((row['seq']! as int) > after) row,
        ],
        'hasMore': false,
        // Only the new client declares readState=1; an old host omits the
        // field, which is exactly what baseline main sees here.
        if (query['readState'] == '1')
          'accountReadSeq': accountRead[conversation] ?? 0,
      });
    }
    return reply(request, {'error': 'not_found'}, status: 404);
  }
}
```
