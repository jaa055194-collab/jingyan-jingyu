// Evidence capture for R3/M4 PR2: a search/notification locate whose target is
// missing from the loaded history.
//
// Same production `ChatPane`, same synthetic 40-message chat, same viewport
// (390x844@1x), theme and fonts on both revisions; the driver only uses APIs
// that exist on the baseline (main@d52950d9), so it compiles and runs
// unchanged on BEFORE and AFTER:
//
//   BEFORE: the unknown locate target falls back to the newest edge and the
//           read ceiling is released (no notice, list jumps to the newest row).
//   AFTER:  the pane asks the runtime for a bounded history load (the default
//           fake returns "not found"), shows 「原消息暂不可查看」 and keeps the
//           current list/read position (the list does not jump to newest).
//
// Run from `apps/client_flutter`:
//   flutter test --no-pub --update-goldens `
//     --dart-define=CAPTURE_STAGE=before|after `
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf `
//     evidence/r3/batch2/M4/p2/locate_unavailable_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/notifications/notification_tap.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../test/ui_test.dart' show TestShellModel;

class _LocateModel extends TestShellModel {
  _LocateModel() {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: 'R3 群聊', kind: 'group'),
    ];
    selectedConversationId = 'g';
    messages = [
      for (var number = 1; number <= 40; number++)
        ShellMessage(
          id: 'history-$number',
          text: '历史消息 $number',
          outgoing: number.isEven,
        ),
    ];
  }

  NotificationOpenRequest? _request;
  final List<String> newestEdgeReports = <String>[];
  int _revision = 0;

  void open({required String messageId, required int seq}) {
    _request = NotificationOpenRequest(
      conversationId: 'g',
      revision: ++_revision,
      messageId: messageId,
      seq: seq,
    );
    notifyListeners();
  }

  @override
  NotificationOpenRequest? get notificationOpenRequest => _request;

  @override
  void chatReachedNewestEdge(String conversationId) {
    newestEdgeReports.add(conversationId);
  }
}

Future<void> _loadFonts(String fontPath, String iconPath) async {
  expect(fontPath, isNotEmpty);
  expect(iconPath, isNotEmpty);
  for (final (family, path) in [
    ('Roboto', fontPath),
    ('Ahem', fontPath),
    ('FlutterTest', fontPath),
    ('MaterialIcons', iconPath),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

double _listOffset(WidgetTester tester) => tester
    .state<ScrollableState>(
      find.descendant(
        of: find.byType(ChatPane),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable && widget.axisDirection == AxisDirection.up,
        ),
      ),
    )
    .position
    .pixels;

void main() {
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  testWidgets('unavailable locate target 390x844 light', (tester) async {
    expect(stage, anyOf('before', 'after'));
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final model = _LocateModel();
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('locate-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (_, _) => ChatPane(model: model),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Scroll into history so the fallback-to-newest edge is visible.
    await tester.drag(
      find.descendant(of: find.byType(ChatPane), matching: find.byType(ListView)),
      const Offset(0, 470),
    );
    await tester.pumpAndSettle();
    final before = _listOffset(tester);
    expect(before, greaterThan(48));

    model.newestEdgeReports.clear();
    model.open(messageId: 'history-999', seq: 999);
    for (var frame = 0; frame < 80; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.takeException(), isNull);
    final banner = find.byKey(const Key('message-locate-unavailable'));
    if (stage == 'before') {
      // Baseline: unknown target falls back to the newest edge and releases
      // the read ceiling.
      expect(banner, findsNothing);
      expect(_listOffset(tester), 0);
      expect(model.newestEdgeReports, isNotEmpty);
    } else {
      // After: honest notice, list position and read position preserved.
      expect(banner, findsOneWidget);
      expect(find.text('原消息暂不可查看'), findsOneWidget);
      expect(_listOffset(tester), before);
      expect(model.newestEdgeReports, isEmpty);
      expect(find.byKey(const Key('message-locate-history-999')), findsNothing);
    }
    await expectLater(
      find.byKey(const Key('locate-evidence')),
      matchesGoldenFile('locate-unavailable-390x844-$stage.png'),
    );
  });
}
