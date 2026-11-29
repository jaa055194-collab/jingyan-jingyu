/// CR-02 时间胶囊 Before/After 证据驱动。
///
/// 同一驱动在基线 worktree（1008f05）与 After 分支上运行：
/// * `--dart-define=CAPTURE_MODE=before`：设置页同场景，断言没有「时间胶囊」入口；
/// * `--dart-define=CAPTURE_MODE=after`：设置页入口 → 胶囊列表（一条未到期锁定、
///   一条已到期等待投递）→ 创建 sheet → 到期查看确认 → 宿主回执后正文。
///
/// 基线路径不得 import 任何新类型；所有交互都通过生产 UI（设置入口/按钮/key）
/// 完成。输出路径由 `--dart-define=CAPTURE_DIR` 指定。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _serverNow = '2026-11-29T12:00:00.000Z';
const _lockedId = 'capsule-fixture-locked';
const _waitingId = 'capsule-fixture-waiting';

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final reads = <String>[];
  final writes = <String>[];

  static Map<String, Object?> _capsule({
    required String id,
    required String openAt,
    required String status,
  }) => {
    'id': id,
    'aiAccountId': 'ai-fixture',
    'openAt': openAt,
    'status': status,
    'createdAt': '2026-11-01T09:00:00.000Z',
  };

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    expect((method, path), ('GET', '/api/v1/accounts/me/ai'));
    reads.add('$method $path');
    return const [
      {'accountId': 'ai-fixture', 'displayName': '小鲸', 'disabled': false},
    ];
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET' && path == '/api/v1/time-capsules') {
      reads.add('$method $path');
      return {
        'capsules': [
          _capsule(
            id: _lockedId,
            openAt: '2031-12-31T20:00:00.000Z',
            status: 'sealed',
          ),
          _capsule(
            id: _waitingId,
            openAt: '2026-11-20T20:00:00.000Z',
            status: 'sealed',
          ),
        ],
        'now': _serverNow,
      };
    }
    if (method == 'GET' &&
        path == '/api/v1/time-capsules/$_waitingId/content') {
      reads.add('$method $path');
      return {
        'id': _waitingId,
        'content': '三年后再看到这段话时，希望你已经成为想成为的人。',
        'status': 'sealed',
        'openAt': '2026-11-20T20:00:00.000Z',
        'deliveredAt': null,
      };
    }
    if (method == 'POST' && path == '/api/v1/time-capsules') {
      writes.add('$method $path');
      expect(retryAuthentication, isFalse);
      expect(body, isNotNull);
      return {
        'capsule': _capsule(
          id: 'capsule-fixture-created',
          openAt: (body!['openAt']! as String),
          status: 'sealed',
        ),
      };
    }
    throw StateError('unexpected fixture request: $method $path');
  }
}

class _CaptureRuntime extends ClientRuntime {
  _CaptureRuntime(HostConnection fixture) {
    connection = fixture;
  }

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  ThemeMode get themeMode => ThemeMode.light;
}

void main() {
  testWidgets('capture time capsules before/after the change', (tester) async {
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const outputDir = String.fromEnvironment('CAPTURE_DIR');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(mode, anyOf('before', 'after'));
    expect(outputDir, isNotEmpty);
    // flutter_test 的默认族是 Ahem；同一份 CJK 字体注册到所有可能被主题/兜底
    // 使用的族名，才能让中文真实渲染而不是方块。
    for (final family in ['Ahem', 'Roboto', 'FlutterTest']) {
      final bytes = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    final iconBytes = File(icons).readAsBytesSync();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
    final directory = Directory(outputDir)..createSync(recursive: true);

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final connection = _FixtureConnection();
    final runtime = _CaptureRuntime(connection);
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
      File('${directory.path}/$name').writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    Future<void> openSettings() async {
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
    }

    // 同场景：基线/After 都把设置列表滚动到同一位置（固定偏移），视口与
    // 主题一致；Before 断言该分区没有「时间胶囊」入口。
    Future<void> scrollSettings() async {
      final list = find
          .descendant(
            of: find.byType(SettingsScreen),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.drag(list, const Offset(0, -320));
      await tester.pumpAndSettle();
    }

    if (mode == 'before') {
      await openSettings();
      expect(find.text('设置'), findsWidgets);
      await scrollSettings();
      expect(find.byKey(const Key('open-time-capsules')), findsNothing);
      expect(find.text('时间胶囊'), findsNothing);
      await capture('before-settings.png');
      await tester.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
      return;
    }

    // After：设置页入口（与基线同一滚动位置、同一视口）。
    await openSettings();
    await scrollSettings();
    final entry = find.byKey(const Key('open-time-capsules'));
    expect(entry, findsOneWidget);
    expect(find.text('时间胶囊'), findsOneWidget);
    await capture('after-settings.png');

    // 胶囊列表：一条未到期锁定、一条已到期等待投递；不显示正文。
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('未到开启时间 · 内容已加密'), findsOneWidget);
    expect(find.text('已到期 · 等待投递'), findsOneWidget);
    expect(find.textContaining('三年后再看到'), findsNothing);
    expect(
      find.byKey(const Key('capsule-view-$_lockedId')),
      findsNothing,
      reason: '未到期胶囊不得提供查看正文入口',
    );
    expect(connection.reads, contains('GET /api/v1/time-capsules'));
    expect(
      connection.reads.where((line) => line.contains('/content')),
      isEmpty,
      reason: '列表阶段不得请求正文',
    );
    await capture('after-list.png');

    // 到期查看确认：确认前不请求正文，宿主回执后才显示。
    await tester.tap(find.byKey(const Key('capsule-view-$_waitingId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-view-dialog')), findsOneWidget);
    expect(find.byKey(const Key('capsule-view-confirm')), findsOneWidget);
    expect(
      connection.reads.where((line) => line.contains('/content')),
      isEmpty,
    );
    await capture('after-view-confirm.png');
    await tester.tap(find.byKey(const Key('capsule-view-confirm')));
    await tester.pumpAndSettle();
    expect(
      connection.reads,
      contains('GET /api/v1/time-capsules/$_waitingId/content'),
    );
    expect(find.byKey(const Key('capsule-view-content')), findsOneWidget);
    expect(find.textContaining('希望你已经成为想成为的人'), findsOneWidget);
    await capture('after-view-content.png');
    await tester.tap(find.byKey(const Key('capsule-view-close')));
    await tester.pumpAndSettle();

    // 创建 sheet：从既有本人 AI 列表选择目标 AI、正文、开启日期时间。
    await tester.tap(find.byKey(const Key('capsules-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('capsule-create-content')), findsOneWidget);
    expect(find.byKey(const Key('capsule-create-ai')), findsOneWidget);
    expect(find.byKey(const Key('capsule-create-open-at')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('capsule-create-content')),
      '写给三年后的你：别忘了我们看过的海。',
    );
    await tester.pumpAndSettle();
    await capture('after-create.png');

    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
  });
}
