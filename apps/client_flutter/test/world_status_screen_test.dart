import 'dart:async';

import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/world/world_status_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

WorldStatusSnapshot _snapshot() => const WorldStatusSnapshot('home', [
  WorldSection('世界布局', WorldReadStatus.present, [
    '空间：home · 版本 3',
    '风格：warm',
    '房间 1 个',
    '· 客厅（2 件家具）',
  ]),
  WorldSection('在场', WorldReadStatus.missing, ['未找到（可能不存在或不可见）']),
  WorldSection('形象', WorldReadStatus.denied, ['未认证或无权限']),
]);

Future<void> _pump(
  WidgetTester tester,
  Future<WorldStatusSnapshot> Function(String spaceId)? load, {
  String initialSpaceId = '',
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: WorldStatusScreen(initialSpaceId: initialSpaceId, load: load),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('renders read-only sections with honest present/missing/denied', (
    tester,
  ) async {
    await _pump(tester, (spaceId) async => _snapshot());
    expect(find.textContaining('不做 3D 渲染'), findsOneWidget);
    expect(find.textContaining('密钥'), findsOneWidget);
    expect(find.byKey(const Key('world-section-世界布局')), findsOneWidget);
    expect(find.byKey(const Key('world-section-在场')), findsOneWidget);
    expect(find.byKey(const Key('world-section-形象')), findsOneWidget);
    expect(find.text('已读取'), findsOneWidget);
    expect(find.text('未找到'), findsOneWidget);
    expect(find.text('无权限'), findsOneWidget);
    expect(find.textContaining('客厅'), findsOneWidget);
  });

  testWidgets('null loader shows unknown and disables refresh', (tester) async {
    await _pump(tester, null);
    expect(find.byKey(const Key('world-status-unknown')), findsOneWidget);
    expect(find.textContaining('未知不代表已配置'), findsWidgets);
    final refresh = tester.widget<TextButton>(
      find.byKey(const Key('world-status-refresh')),
    );
    expect(refresh.onPressed, isNull);
  });

  testWidgets('loader failure becomes unknown without leaking details', (
    tester,
  ) async {
    await _pump(
      tester,
      (_) async => throw const HostRequestException(
        Failure(FailureCode.unavailable, 'transport detail secret-token'),
      ),
    );
    expect(find.byKey(const Key('world-status-unknown')), findsOneWidget);
    expect(find.textContaining('secret-token'), findsNothing);
  });

  testWidgets('passes trimmed space id and shows loading until completion', (
    tester,
  ) async {
    String? seen;
    var calls = 0;
    final completer = Completer<WorldStatusSnapshot>();
    await tester.pumpWidget(
      MaterialApp(
        home: WorldStatusScreen(
          load: (spaceId) {
            seen = spaceId;
            calls++;
            // Let the initial load settle so the refresh button is enabled.
            return calls == 1 ? Future.value(_snapshot()) : completer.future;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(seen, isEmpty);
    await tester.enterText(find.byKey(const Key('world-space-id')), '  home  ');
    await tester.tap(find.byKey(const Key('world-status-refresh')));
    await tester.pump();
    expect(seen, 'home');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    completer.complete(_snapshot());
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('已读取'), findsOneWidget);
  });

  testWidgets(
    'help copy states explicit spaceId, safe metadata, unknown!=error',
    (tester) async {
      await _pump(tester, (spaceId) async => _snapshot());
      expect(find.byKey(const Key('world-help')), findsOneWidget);
      expect(find.textContaining('需显式填写空间标识'), findsOneWidget);
      expect(find.textContaining('不做 3D 渲染'), findsOneWidget);
      expect(find.textContaining('密钥'), findsOneWidget);
      expect(find.textContaining('未知≠错误'), findsWidgets);
    },
  );

  testWidgets('explicit-spaceId hint appears empty and clears once typed', (
    tester,
  ) async {
    await _pump(tester, (spaceId) async => _snapshot());
    final hint = find.byKey(const Key('world-space-unconfigured'));
    expect(hint, findsOneWidget);
    expect(find.textContaining('未填写空间标识'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('world-space-id')), 'home');
    await tester.pump();
    expect(hint, findsNothing);
  });

  testWidgets('unknown copy distinguishes unknown from error/config', (
    tester,
  ) async {
    await _pump(tester, null);
    expect(find.byKey(const Key('world-status-unknown')), findsOneWidget);
    expect(find.textContaining('未知≠错误'), findsWidgets);
    expect(find.textContaining('未知不代表已配置，也不代表未配置'), findsOneWidget);
  });

  testWidgets('settings exposes one world status entry and opens the screen', (
    tester,
  ) async {
    final model = TestShellModel()
      ..connectedAccountId = 'owner'
      ..online = true;
    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: model,
          builder: (_, _) =>
              Scaffold(body: DeveloperSettingsScreen(model: model)),
        ),
      ),
    );
    await tester.scrollUntilVisible(
      find.byKey(const Key('open-world-status')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-world-status')));
    await tester.pumpAndSettle();
    expect(find.byType(WorldStatusScreen), findsOneWidget);
    // TestShellModel is not a ClientRuntime, so no connection -> honest unknown.
    expect(find.byKey(const Key('world-status-unknown')), findsOneWidget);
  });

  testWidgets(
    'query area keeps the field, empty hint and refresh as one tool',
    (tester) async {
      await _pump(tester, (spaceId) async => _snapshot());
      expect(find.text('只读检查'), findsOneWidget);
      expect(find.byKey(const Key('world-space-id')), findsOneWidget);
      expect(find.byKey(const Key('world-space-unconfigured')), findsOneWidget);
      final refresh = tester.widget<TextButton>(
        find.byKey(const Key('world-status-refresh')),
      );
      expect(refresh.onPressed, isNotNull);
    },
  );

  testWidgets('each section owns a status capsule with colour and words', (
    tester,
  ) async {
    await _pump(tester, (spaceId) async => _snapshot());
    for (final (title, label) in const [
      ('世界布局', '已读取'),
      ('在场', '未找到'),
      ('形象', '无权限'),
    ]) {
      final section = find.byKey(Key('world-section-$title'));
      final pill = find.byKey(Key('world-section-pill-$title'));
      expect(pill, findsOneWidget, reason: title);
      expect(find.descendant(of: section, matching: pill), findsOneWidget);
      expect(
        find.descendant(of: pill, matching: find.text(label)),
        findsOneWidget,
      );
    }
  });

  testWidgets('unknown block stays neutral instead of an error colour', (
    tester,
  ) async {
    await _pump(tester, null);
    final block = find.byKey(const Key('world-status-unknown'));
    expect(block, findsOneWidget);
    final palette = JyPalette.of(tester.element(block));
    final stateLine = tester.widget<Text>(
      find.text('状态未知（未知≠错误）：未连接宿主或读取失败；不会自动重试。'),
    );
    expect(stateLine.style?.color, palette.text1);
    expect(stateLine.style?.color, isNot(palette.danger));
    // Unknown is not an error: no error glyph or danger text in that block.
    expect(
      find.descendant(of: block, matching: find.byIcon(Icons.error_outline)),
      findsNothing,
    );
  });

  testWidgets('status page holds at 200% text scale on a phone', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: WorldStatusScreen(load: (spaceId) async => _snapshot()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('已读取'), findsOneWidget);
    expect(find.byKey(const Key('world-status-refresh')), findsOneWidget);
  });
}
