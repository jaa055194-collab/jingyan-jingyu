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

/// CR-06 shared-goal evidence driver.
///
/// Runs the real `WhaleChatApp` + `ClientRuntime` at 390x844/DPR1/light against
/// a fixture [HostConnection]. The same file runs on the baseline revision with
/// `CAPTURE_MODE=before`: it never imports a goals type and never reads a
/// `Routes.goals*` constant (both are new in the After revision), and only the
/// settings stage is captured there. Every path below is therefore a wire
/// literal rather than the new constant, on purpose.
class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<(String, String)> requests = [];
  bool aiChecked = false;

  static const List<String> _days = [
    '2026-11-23',
    '2026-11-24',
    '2026-11-25',
    '2026-11-26',
    '2026-11-27',
    '2026-11-28',
    '2026-11-29',
  ];

  Map<String, Object?> _goal({
    required String id,
    required String subject,
    required String displayName,
    required String title,
    required String note,
    required bool checkedToday,
    required int currentStreak,
    required int bestStreak,
    required Set<String> checkedDays,
  }) => {
    'id': id,
    'subjectAccountId': subject,
    'subjectDisplayName': displayName,
    'cadence': 'daily',
    'utcOffsetMinutes': 480,
    'title': title,
    'note': note,
    'createdAt': '2026-11-23T02:00:00.000Z',
    'archivedAt': null,
    'checkDay': '2026-11-29',
    'checkedToday': checkedToday,
    'currentStreak': currentStreak,
    'bestStreak': bestStreak,
    'recentDays': [
      for (final day in _days)
        {'day': day, 'checked': checkedDays.contains(day)},
    ],
  };

  Map<String, Object?> _ownerGoal() => _goal(
    id: 'goal-1',
    subject: 'fixture-owner',
    displayName: 'Owner',
    title: '每日晨跑',
    note: '沿江五公里',
    checkedToday: true,
    currentStreak: 3,
    bestStreak: 9,
    checkedDays: const {'2026-11-27', '2026-11-28', '2026-11-29'},
  );

  Map<String, Object?> _aiGoal() => aiChecked
      ? _goal(
          id: 'goal-2',
          subject: 'fixture-ai',
          displayName: '小鲸',
          title: '每日喝水',
          note: '每天八杯水',
          checkedToday: true,
          currentStreak: 3,
          bestStreak: 3,
          checkedDays: const {'2026-11-28', '2026-11-29'},
        )
      : _goal(
          id: 'goal-2',
          subject: 'fixture-ai',
          displayName: '小鲸',
          title: '每日喝水',
          note: '每天八杯水',
          checkedToday: false,
          currentStreak: 2,
          bestStreak: 2,
          checkedDays: const {'2026-11-28'},
        );

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    requests.add((method, path));
    expect(method, 'GET');
    expect(body, isNull);
    expect(query, isNull);
    if (path == '/api/v1/goals') return [_ownerGoal(), _aiGoal()];
    if (path == '/api/v1/accounts/me/ai') {
      return const [
        {'accountId': 'fixture-ai', 'displayName': '小鲸', 'disabled': false},
      ];
    }
    throw StateError('unexpected list $method $path');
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
    requests.add((method, path));
    expect(retryAuthentication, isFalse, reason: 'no automatic write retry');
    expect(query, isNull);
    if (method == 'POST' && path == '/api/v1/goals/goal-2/checks') {
      expect(body, isNull, reason: 'the client never submits a check day');
      aiChecked = true;
      return {'goal': _aiGoal(), 'duplicate': false};
    }
    throw StateError('unexpected request $method $path');
  }
}

class _FixtureRuntime extends ClientRuntime {
  _FixtureRuntime(HostConnection fixture) {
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
  testWidgets(
    'capture shared-goal settings entry, list, create sheet and check-in',
    (tester) async {
      const output = String.fromEnvironment('CAPTURE_PATH');
      const mode = String.fromEnvironment(
        'CAPTURE_MODE',
        defaultValue: 'after',
      );
      const stage = String.fromEnvironment(
        'CAPTURE_STAGE',
        defaultValue: 'settings',
      );
      const font = String.fromEnvironment('CAPTURE_CJK_FONT');
      const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
      expect(output, isNotEmpty);
      expect(mode, anyOf('before', 'after'));
      expect(stage, anyOf('settings', 'list', 'create', 'checked'));
      if (mode == 'before') expect(stage, 'settings');
      // The default theme resolves unstyled text through `Roboto`; older
      // harnesses used `Ahem`. Load the CJK font under both (plus the current
      // `FlutterTest` family) so the renders show Chinese text, not tofu.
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
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final connection = _FixtureConnection();
      final runtime = _FixtureRuntime(connection);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: runtime),
        ),
      );
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();

      Future<void> capture(String path) async {
        expect(tester.takeException(), isNull);
        final painter =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final png = await tester.runAsync(() async {
          final pixels = await painter.toImage();
          try {
            expect((pixels.width, pixels.height), (390, 844));
            return await pixels.toByteData(format: ui.ImageByteFormat.png);
          } finally {
            pixels.dispose();
          }
        });
        File(path).writeAsBytesSync(
          png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
        );
      }

      // Same fixture and same scroll anchor on both revisions: the bottom of the
      // settings page, where the 创作与陪伴 section lives in the After revision.
      final scrollable = find
          .descendant(
            of: find.byType(SettingsScreen),
            matching: find.byType(Scrollable),
          )
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      // The lazy extent estimate grows as skipped children are built. Settle it
      // so both revisions capture the true bottom of the same settings page.
      var rounds = 0;
      while ((position.pixels - position.maxScrollExtent).abs() >= 1 &&
          rounds < 10) {
        position.jumpTo(position.maxScrollExtent);
        await tester.pumpAndSettle();
        rounds++;
      }
      expect((position.pixels - position.maxScrollExtent).abs(), lessThan(1));
      expect(find.text('设置'), findsOneWidget);
      final entry = find.byKey(const Key('open-goals'));
      if (mode == 'before') {
        expect(entry, findsNothing);
        expect(find.text('创作与陪伴'), findsNothing);
        expect(find.text('共同目标'), findsNothing);
        expect(connection.requests, isEmpty);
        await capture(output);
        await tester.pumpWidget(const SizedBox.shrink());
        runtime.dispose();
        return;
      }

      expect(entry, findsOneWidget);
      expect(find.text('创作与陪伴'), findsOneWidget);
      expect(find.text('共同目标'), findsOneWidget);
      final rect = tester.getRect(entry);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(844));
      expect(connection.requests, isEmpty, reason: 'no read before opening');
      if (stage == 'settings') {
        await capture(output);
        await tester.pumpWidget(const SizedBox.shrink());
        runtime.dispose();
        return;
      }

      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(
        connection.requests,
        contains(('GET', '/api/v1/goals')),
        reason: 'opening reads the host goal list exactly once',
      );
      expect(find.text('每日晨跑'), findsOneWidget);
      expect(find.text('每日喝水'), findsOneWidget);
      expect(find.text('我的目标'), findsOneWidget);
      expect(find.text('她的目标 · 小鲸'), findsOneWidget);
      expect(find.text('连续 3 天 · 最佳 9 天'), findsOneWidget);
      expect(find.text('连续 2 天 · 最佳 2 天'), findsOneWidget);
      expect(find.byKey(const Key('goal-badge-goal-1-3')), findsOneWidget);
      expect(find.byKey(const Key('goal-badge-goal-1-30')), findsNothing);
      expect(find.byKey(const Key('goal-checked-goal-1')), findsOneWidget);
      expect(find.byKey(const Key('goal-check-goal-2')), findsOneWidget);
      expect(find.textContaining('不含 AI 教练提醒'), findsOneWidget);
      if (stage == 'list') {
        await capture(output);
        await tester.pumpWidget(const SizedBox.shrink());
        runtime.dispose();
        return;
      }
      if (stage == 'create') {
        await tester.tap(find.byKey(const Key('goals-create')));
        await tester.pumpAndSettle();
        expect(find.text('新建共同目标'), findsOneWidget);
        expect(find.byKey(const Key('goal-create-title')), findsOneWidget);
        expect(find.byKey(const Key('goal-create-note')), findsOneWidget);
        expect(find.byKey(const Key('goal-create-offset')), findsOneWidget);
        expect(find.textContaining('时区偏移（创建时固定）'), findsOneWidget);
        expect(find.textContaining('创建时提交的时区偏移'), findsOneWidget);
        // An empty title never reaches the host: no create request is issued.
        final before = connection.requests.length;
        await tester.tap(find.byKey(const Key('goal-create-submit')));
        await tester.pumpAndSettle();
        expect(find.text('请输入目标标题'), findsOneWidget);
        expect(connection.requests.length, before);
        await capture(output);
        await tester.pumpWidget(const SizedBox.shrink());
        runtime.dispose();
        return;
      }

      // stage == checked: explicit check-in on the AI goal; the card and its
      // badge change only after the fixture host receipt.
      await tester.tap(find.byKey(const Key('goal-check-goal-2')));
      await tester.pumpAndSettle();
      expect(
        connection.requests,
        contains(('POST', '/api/v1/goals/goal-2/checks')),
      );
      expect(find.byKey(const Key('goal-checked-goal-2')), findsOneWidget);
      expect(find.text('连续 3 天 · 最佳 3 天'), findsOneWidget);
      expect(find.byKey(const Key('goal-badge-goal-2-3')), findsOneWidget);
      expect(find.textContaining('宿主已记录 2026-11-29 打卡'), findsOneWidget);
      await capture(output);
      await tester.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
    },
  );
}
