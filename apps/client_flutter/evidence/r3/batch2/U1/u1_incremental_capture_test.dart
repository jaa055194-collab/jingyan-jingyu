// R3/U1 incremental Before/After capture driver.
//
// This file deliberately uses only APIs that exist on both baseline 4e68c9b63
// and the U1 branch, so the exact same driver produces the paired captures:
//   * baseline worktree: --dart-define=CAPTURE_STAGE=before
//   * U1 branch:         --dart-define=CAPTURE_STAGE=after
// Run from `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=U1_CAPTURE=true --dart-define=CAPTURE_STAGE=before|after \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/U1/u1_incremental_capture_test.dart
//
// Captures are real Flutter widget renders on a synthetic host, not device
// screenshots. Each paired scenario uses the same viewport, theme, font, data
// and state; before/after assertions keep the baseline bug and the fixed state
// distinguishable.
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/attachments/content_ref_download_card.dart';
import 'package:client_flutter/features/attachments/my_attachments_controller.dart';
import 'package:client_flutter/features/attachments/my_attachments_screen.dart';
import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/search_matrix_test.dart' show Recorder, link;
import '../../../../test/support/scheduled_messages_fixture.dart';

const String _stage = String.fromEnvironment('CAPTURE_STAGE');
const bool _capture = bool.fromEnvironment('U1_CAPTURE');
const String _font = String.fromEnvironment('CAPTURE_CJK_FONT');
const String _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const Key _captureKey = Key('u1-capture');

bool get _before => _stage == 'before';
bool get _after => _stage == 'after';

Future<void> _loadFonts() async {
  expect(_font, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(_icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  for (final (family, path) in [
    ('Roboto', _font),
    ('Ahem', _font),
    ('FlutterTest', _font),
    ('MaterialIcons', _icons),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

ThemeData _theme(Brightness brightness) {
  final base = buildAppTheme(brightness);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

void _viewport(WidgetTester tester, Size size, {double textScale = 1}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

MyAttachmentItem _item(
  int i, {
  String kind = 'file',
  String mime = 'application/pdf',
}) => MyAttachmentItem.fromJson(<String, Object?>{
  'refId': 'ref_row_${i.toString().padLeft(2, '0')}',
  'sourceKind': 'message',
  'sourceId': 'msg_row_$i',
  'slot': 'attachment',
  'scopeId': 'conv_row_$i',
  'attachmentId': 'att_row_$i',
  'kind': kind,
  'mime': mime,
  'size': 2048,
  'revision': 1,
  'contentVersion': 1,
  'createdAt': '2026-12-21T01:00:00.000000Z',
});

class _SettingsModel extends ClientRuntime {
  final bool? permission = false;

  @override
  bool? get notificationPermission => permission;

  @override
  bool get agentNotificationsEnabled => true;

  @override
  bool get hideNotificationBody => false;

  @override
  bool get online => true;

  @override
  String? get connectedAccountId => 'u1-capture-owner';

  @override
  Future<void> setAgentNotificationsEnabled(bool value) async {}

  @override
  Future<void> setHideNotificationBody(bool value) async {}
}

Future<void> _captureGolden(WidgetTester tester, String name) async {
  await expectLater(
    find.byKey(_captureKey),
    matchesGoldenFile('capture/$_stage-$name.png'),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets(
    'U1 capture: attachments load-more failure at phone list end',
    skip: !_capture || !(_before || _after),
    (tester) async {
      await _loadFonts();
      _viewport(tester, const Size(390, 844));
      final controller = MyAttachmentsController(
        deps: MyAttachmentsControllerDeps(
          readAccess: () => ContentRefAccess.ready,
          pageSize: 2,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                if (cursor == null) {
                  return MyAttachmentsPage(
                    items: [_item(1), _item(2), _item(3), _item(4)],
                    nextCursor: 'u1-page-2',
                  );
                }
                throw const HostRequestException(
                  Failure(FailureCode.unavailable, 'offline'),
                );
              },
        ),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light),
            home: MyAttachmentsScreen(controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.drag(
        find.byKey(const Key('my-attachments-list')),
        const Offset(0, -2400),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('my-attachments-load-more')));
      await tester.pumpAndSettle();
      final failure = find.text('加载更多失败：宿主暂不可用');
      expect(failure, _before ? findsNothing : findsOneWidget);
      expect(failure.hitTestable(), _before ? findsNothing : findsOneWidget);
      expect(tester.takeException(), isNull);
      await _captureGolden(tester, 'attachments-load-more-390x844');
    },
  );

  testWidgets(
    'U1 capture: disconnected file card states the limit before tap',
    skip: !_capture || !(_before || _after),
    (tester) async {
      await _loadFonts();
      _viewport(tester, const Size(390, 844), textScale: 2);
      final view = ContentRefView.fromItem(_item(1));
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: ContentRefDownloadCard(
                  view: view,
                  keyPrefix: 'file-ref_row_01',
                  downloader: null,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = tester.widget<FilledButton>(
        find.byKey(const Key('file-ref_row_01-download')),
      );
      expect(button.onPressed, isNotNull);
      expect(
        find.textContaining('当前会话不可下载'),
        _before ? findsNothing : findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await _captureGolden(tester, 'file-card-disconnected-390x844-2x');
    },
  );

  testWidgets(
    'U1 capture: system notification denial is visible in settings',
    skip: !_capture || !(_before || _after),
    (tester) async {
      await _loadFonts();
      _viewport(tester, const Size(390, 844));
      final model = _SettingsModel();
      addTearDown(model.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light),
            home: Scaffold(
              body: ListenableBuilder(
                listenable: model,
                builder: (context, _) =>
                    SettingsScreen(model: model, onBack: () {}),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('通知'), 200);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-agent-notifications')),
        200,
      );
      await tester.pumpAndSettle();
      expect(find.text('系统通知权限已拒绝'), _before ? findsNothing : findsOneWidget);
      if (_after) {
        await tester.ensureVisible(
          find.byKey(const Key('settings-notification-permission-denied')),
        );
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      await _captureGolden(tester, 'settings-notification-denied-390x844');
    },
  );

  testWidgets(
    'U1 capture: search link actions at 200% text',
    skip: !_capture || !(_before || _after),
    (tester) async {
      await _loadFonts();
      _viewport(tester, const Size(360, 844), textScale: 2);
      final recorder = Recorder()
        ..outcome = SearchLoaded([link()], domain: SearchDomain.link);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light),
            home: SearchScreen(
              search: recorder.call,
              initialDomain: SearchDomain.link,
              onOpenHit: (_) async {},
              onOpenConversation: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('search-query')), '鲸落');
      await tester.tap(find.byKey(const Key('search-submit')));
      await tester.pumpAndSettle();
      final error = tester.takeException();
      expect(error, _before ? isNotNull : isNull);
      final action = find.byKey(
        const Key('search-act-msg-link|https://example.com/jingyu'),
      );
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      expect(action, findsOneWidget);
      await _captureGolden(tester, 'search-link-hit-360x844-2x');
    },
  );

  group('scheduled captures', () {
    late ScheduledMessagesFixture fixture;
    late ClientRuntime runtime;

    setUp(() async {
      fixture = await ScheduledMessagesFixture.create();
      runtime = await fixture.open();
    });

    tearDown(() async {
      runtime.dispose();
      await fixture.cleanup();
    });

    Future<void> openSchedule(WidgetTester tester) async {
      await _loadFonts();
      _viewport(tester, const Size(360, 844), textScale: 2);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await showScheduleChat(tester, runtime, boundary: _captureKey);
    }

    testWidgets(
      'U1 capture: schedule review actions at 200% text',
      skip: !_capture || !(_before || _after),
      (tester) async {
        await openSchedule(tester);
        await tapScheduleAndWait(
          tester,
          'open-scheduled-messages',
          'schedule-compose',
        );
        await tapSchedule(tester, 'schedule-compose');
        await enterScheduleFields(tester);
        await tapSchedule(tester, 'schedule-review');
        expect(find.byKey(const Key('schedule-confirm')), findsOneWidget);
        final error = tester.takeException();
        expect(error, _before ? isNotNull : isNull);
        await _captureGolden(tester, 'schedule-review-360x844-2x');
      },
    );

    testWidgets(
      'U1 capture: scheduled history title at 200% text',
      skip: !_capture || !(_before || _after),
      (tester) async {
        fixture.seed(
          'u1-cancel',
          'cancelled',
          at: DateTime.utc(2026, 12, 22, 9),
        );
        await openSchedule(tester);
        await tapScheduleAndWait(
          tester,
          'open-scheduled-messages',
          'schedule-compose',
        );
        await tapSchedule(tester, 'schedule-tab-history');
        await tapScheduleAndWait(
          tester,
          'schedule-history-cancelled',
          'schedule-row-u1-cancel',
        );
        expect(find.textContaining('历史 · 已取消/未发送'), findsWidgets);
        final error = tester.takeException();
        expect(error, _before ? isNotNull : isNull);
        await _captureGolden(tester, 'schedule-history-title-360x844-2x');
      },
    );
  });
}
