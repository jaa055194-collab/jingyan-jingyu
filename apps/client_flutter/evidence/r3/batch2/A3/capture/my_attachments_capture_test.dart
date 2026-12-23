// AFTER evidence capture for R3/A3: the new 「我的附件」 list (reference-based,
// with source/permission/version metadata and per-row actions).
//
// Runs only on this PR's revision (the screen does not exist on the baseline);
// the paired BEFORE capture is `legacy-attachments-390x844-before.png` from
// `legacy_attachments_capture_test.dart` on the baseline (old read-only
// 「附件列表」 entry destination). Same viewport, theme and file/image/audio rows.
//
// From `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=CAPTURE_STAGE=after \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/A3/capture/my_attachments_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/attachments/my_attachments_controller.dart';
import 'package:client_flutter/features/attachments/my_attachments_screen.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

MyAttachmentItem _item(
  int i, {
  required String refId,
  required String sourceKind,
  required String scopeId,
  required String kind,
  required String mime,
  required int size,
  required String createdAt,
}) => MyAttachmentItem.fromJson(<String, Object?>{
  'refId': refId,
  'sourceKind': sourceKind,
  'sourceId': 'src_$i',
  'slot': 'attachment',
  'scopeId': scopeId,
  'attachmentId': 'att_$i',
  'kind': kind,
  'mime': mime,
  'size': size,
  'revision': 1,
  'contentVersion': 1,
  'createdAt': createdAt,
});

final List<MyAttachmentItem> _items = <MyAttachmentItem>[
  _item(
    1,
    refId: 'ref_HoaBfTGhkMaL1xBKjUdsiQ7QkJnoTrbc',
    sourceKind: 'message',
    scopeId: 'conv_a',
    kind: 'file',
    mime: 'application/pdf',
    size: 12345,
    createdAt: '2026-12-21T01:30:00.000000Z',
  ),
  _item(
    2,
    refId: 'ref_HUS4v6A_mez7WbL0HI3V8TGMBsb6UfGz',
    sourceKind: 'message',
    scopeId: 'conv_b',
    kind: 'image',
    mime: 'image/png',
    size: 245760,
    createdAt: '2026-12-20T08:15:00.000000Z',
  ),
  _item(
    3,
    refId: 'ref_Q2vXyZ7kLmN0pQrS8tUvWxYz1AbCdEfG',
    sourceKind: 'moment',
    scopeId: 'acc_alice',
    kind: 'file',
    mime: 'audio/mp4',
    size: 81920,
    createdAt: '2026-12-19T12:00:00.000000Z',
  ),
  _item(
    4,
    refId: 'ref_R3sTuV9wXyZ1aBcD4eFgH5iJkLmN6oPq',
    sourceKind: 'group_file',
    scopeId: 'conv_c',
    kind: 'file',
    mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    size: 36864,
    createdAt: '2026-12-18T02:45:00.000000Z',
  ),
];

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
  // Chip labels come from ChipThemeData, not from textTheme: load the CJK
  // font into that style too so filter chips render real Chinese text.
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
  );
}

MyAttachmentsController _controller() => MyAttachmentsController(
  deps: MyAttachmentsControllerDeps(
    readAccess: () => ContentRefAccess.ready,
    loadPage: ({
      required limit,
      cursor,
      sourceKind,
      conversationId,
    }) async => MyAttachmentsPage(items: _items, nextCursor: null),
  ),
);

Future<void> _capture(
  WidgetTester tester, {
  required Size size,
  required String name,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final controller = _controller();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('my-attachments-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: MyAttachmentsScreen(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await expectLater(
    find.byKey(const Key('my-attachments-evidence')),
    matchesGoldenFile(name),
  );
}

void main() {
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  testWidgets('my attachments 390x844 light', (tester) async {
    expect(stage, 'after');
    await _loadFonts(font, icons);
    await _capture(
      tester,
      size: const Size(390, 844),
      name: 'my-attachments-390x844-after.png',
    );
  });

  testWidgets('my attachments 1280x960 light', (tester) async {
    expect(stage, 'after');
    await _loadFonts(font, icons);
    await _capture(
      tester,
      size: const Size(1280, 960),
      name: 'my-attachments-1280x960-after.png',
    );
  });

  testWidgets('my attachments keyset pagination 390x844 light', (
    tester,
  ) async {
    expect(stage, 'after');
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final cursors = <String?>[];
    final controller = MyAttachmentsController(
      deps: MyAttachmentsControllerDeps(
        readAccess: () => ContentRefAccess.ready,
        loadPage: ({
          required limit,
          cursor,
          sourceKind,
          conversationId,
        }) async {
          cursors.add(cursor);
          return cursor == null
              ? MyAttachmentsPage(
                  items: _items.take(2),
                  nextCursor: 'opaque-cursor-page-2',
                )
              : MyAttachmentsPage(
                  items: _items.skip(2),
                  nextCursor: null,
                );
        },
      ),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('my-attachments-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: MyAttachmentsScreen(controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('my-attachments-evidence')),
      matchesGoldenFile('my-attachments-page1-390x844-after.png'),
    );

    // Keyset continuation: the opaque host cursor is passed back verbatim and
    // page 2 appends without duplicating page 1.
    final more = find.byKey(const Key('my-attachments-load-more'));
    await tester.scrollUntilVisible(
      more,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('my-attachments-evidence')),
      matchesGoldenFile('my-attachments-pagination-390x844-after.png'),
    );
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(cursors, [null, 'opaque-cursor-page-2']);
    expect(controller.items.map((view) => view.refId).toList(), [
      for (final item in _items) item.refId,
    ]);
    final last = find.byKey(Key('my-attachment-${_items.last.refId}'));
    await tester.scrollUntilVisible(
      last,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('my-attachments-evidence')),
      matchesGoldenFile('my-attachments-page2-390x844-after.png'),
    );
  });
}
