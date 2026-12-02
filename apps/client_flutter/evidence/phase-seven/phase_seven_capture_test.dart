/// 阶段七（语音与通话完整化）Before / After 共享捕获驱动。
///
/// 同一个文件在基线 worktree（本地快照 commit `3232a28`，对应 GitHub main
/// `043c5e0`）与 After 工作树上运行：
///
/// * `--dart-define=CAPTURE_MODE=before`：基线树断言聊天气泡/设置页没有本切片
///   新增的入口（`open-voice-call` / `open-voice-room`；设置页只有旧的只读
///   「语音音色」入口 `open-voice-profile`）；
/// * `--dart-define=CAPTURE_MODE=after`：候选树断言同一位置出现「语音通话」
///   （1:1 会话）与「群语音房」（群会话）入口，设置页入口改为「音色工作台」。
///
/// 驱动只 import 基线里已存在的生产类型（`WhaleChatApp` / `ClientRuntime` /
/// `ShellConversation` / `ShellMessage` / `HostConnection`），不 import 任何
/// 本切片新增的 screen / API 类型，因此基线树也能编译。所有交互都走生产 UI
/// 的 key / tooltip，不触网、不读真实账号、不注入播放通道。
///
/// 视口：390 × 844 逻辑像素、DPR 1；浅色主题（`ThemeMode.light`）。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _directId = 'phase7-direct';
const _groupId = 'phase7-group';

/// 合成宿主连接：本切片页面在打开/选中时会做少量读请求；这里只回答显式
/// 列出的安全读模型，其余请求一律抛出，避免静默伪造。
class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final reads = <String>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    reads.add('$method $path');
    if (method == 'POST' && path.endsWith('/ack')) {
      return <String, Object?>{'acknowledgedSeq': 0};
    }
    if (method == 'GET') {
      return <String, Object?>{};
    }
    throw StateError('unexpected fixture request: $method $path');
  }

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    reads.add('GET $path');
    return <String, Object?>{};
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    reads.add('GET $path');
    return <String, Object?>{};
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    reads.add('$method $path');
    if (path == '/api/v1/accounts/me/ai') {
      return const <Object?>[
        {'accountId': 'fixture-ai', 'displayName': '小鲸', 'disabled': false},
      ];
    }
    return const <Object?>[];
  }

  @override
  Future<void> close() async {}
}

/// 只覆盖 UI 需要的运行时状态；不初始化、不读本机文件、不连宿主。
class _CaptureRuntime extends ClientRuntime {
  _CaptureRuntime(HostConnection fixture, {String? selected}) {
    connection = fixture;
    _selected = selected;
  }

  String? _selected;

  static const _conversations = <ShellConversation>[
    ShellConversation(
      id: _directId,
      title: '小鲸',
      preview: '今天也想听你说说话。',
      kind: 'direct',
    ),
    ShellConversation(
      id: _groupId,
      title: '鲸群 · 晚间语音',
      preview: '阿岚：晚上语音房见',
      unread: 2,
      kind: 'group',
    ),
  ];

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  bool get authenticated => true;
  @override
  bool get locked => false;
  @override
  bool get busy => false;
  @override
  String? get error => null;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  double get fontScale => 1;
  @override
  bool get aiConsentGranted => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => true;
  @override
  bool get autoStart => false;

  @override
  List<ShellConversation> get conversations => _conversations;

  @override
  bool get conversationsLoaded => true;

  @override
  String? get selectedConversationId => _selected;

  @override
  Future<void> selectConversation(String id) async {
    _selected = id;
    notifyListeners();
  }

  @override
  List<ShellMessage> get messages {
    if (_selected == _directId) {
      return const <ShellMessage>[
        ShellMessage(
          id: 'phase7-m1',
          text: '今天过得好吗？',
          senderOwnedAi: true,
          copyText: '今天过得好吗？',
        ),
        ShellMessage(
          id: 'phase7-m2',
          text: '还不错，刚到家。',
          outgoing: true,
          copyText: '还不错，刚到家。',
        ),
      ];
    }
    return const <ShellMessage>[
      ShellMessage(
        id: 'phase7-g1',
        text: '晚上好，群里今晚都开着语音房。',
        copyText: '晚上好，群里今晚都开着语音房。',
      ),
    ];
  }
}

void main() {
  testWidgets('capture phase-seven chat and settings surfaces', (tester) async {
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(mode, anyOf('before', 'after'));
    expect(stage, anyOf('direct', 'group', 'settings'));
    expect(directory, isNotEmpty);

    // Android 是通话/语音房入口唯一接线的平台（Windows 客户端暂停）；测试里
    // 显式覆盖目标平台，避免宿主平台不同导致入口条件差异。
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    // flutter_test 默认字体族是 Ahem/Roboto/FlutterTest；把同一份 SimHei 注册到
    // 所有可能被主题/兜底使用的族名，中文才不是豆腐块；图标用 MaterialIcons。
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    final output = Directory(directory)..createSync(recursive: true);

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final connection = _FixtureConnection();
    final runtime = _CaptureRuntime(
      connection,
      selected: switch (stage) {
        'direct' => _directId,
        'group' => _groupId,
        _ => null,
      },
    );
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: WhaleChatApp(model: runtime),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      final painter =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        final pixels = await painter.toImage();
        try {
          expect((pixels.width, pixels.height), (390, 844));
          return await pixels.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          pixels.dispose();
        }
      });
      File('${output.path}/$mode-$name.png').writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    if (stage == 'settings') {
      // 同场景：设置页同一条目区域。Before 是旧只读「语音音色」
      // (`open-voice-profile`)；After 是「音色工作台」(`open-voice-workbench`)，
      // 后者已移入设置页的「开发者」子页。
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      final settingsScroll = find
          .descendant(
            of: find.byType(SettingsScreen),
            matching: find.byType(Scrollable),
          )
          .first;
      if (mode == 'after') {
        final developer = find.byKey(const Key('open-developer-settings'));
        await tester.scrollUntilVisible(
          developer,
          240,
          scrollable: settingsScroll,
          maxScrolls: 120,
        );
        await tester.pumpAndSettle();
        await tester.tap(developer);
        await tester.pumpAndSettle();
      }
      final entry = find.byKey(
        Key(mode == 'after' ? 'open-voice-workbench' : 'open-voice-profile'),
      );
      // 懒构建长列表：先滚动到目标条目（两侧用同一目标/滚动步长），
      // 再把条目放进视口固定位置后截图。After 在开发者子页内滚动。
      final entryScroll = mode == 'after'
          ? find.byType(Scrollable).first
          : settingsScroll;
      await tester.scrollUntilVisible(
        entry,
        240,
        scrollable: entryScroll,
        maxScrolls: 120,
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      expect(entry, findsOneWidget);
      if (mode == 'after') {
        expect(find.text('音色工作台'), findsOneWidget);
        expect(find.byKey(const Key('open-voice-profile')), findsNothing);
      } else {
        expect(find.text('语音音色'), findsOneWidget);
        expect(find.byKey(const Key('open-voice-workbench')), findsNothing);
      }
      expect(connection.reads, isEmpty, reason: '只读入口，不请求宿主');
      await capture('settings-voice-entry');
    } else {
      // 1:1 会话 → 通话入口；群会话 → 群语音房入口。两棵树都停在同一会话：
      // 从会话列表点同一行进入聊天（生产 UI 路径），不直接改内部选中态。
      final id = stage == 'direct' ? _directId : _groupId;
      final title = stage == 'direct' ? '小鲸' : '鲸群 · 晚间语音';
      final row = find.byKey(ValueKey<String>(id));
      expect(row, findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.text(title), findsWidgets);
      final entry = find.byKey(
        Key(stage == 'direct' ? 'open-voice-call' : 'open-voice-room'),
      );
      if (mode == 'after') {
        expect(entry, findsOneWidget);
        expect(tester.getRect(entry).right, lessThanOrEqualTo(390));
      } else {
        expect(entry, findsNothing);
        expect(find.byTooltip('语音通话（仅本人 AI 私聊）'), findsNothing);
        expect(find.byTooltip('群语音房'), findsNothing);
      }
      await capture(stage == 'direct' ? 'chat-direct' : 'chat-group');
    }

    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    connection.close();
  });
}
