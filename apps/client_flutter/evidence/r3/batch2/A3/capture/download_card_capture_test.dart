// AFTER evidence capture for R3/A3: real `ContentRefDownloadCard` states on the
// shared downloader (A2 `ContentDownloader`): idle, verified download with
// save/share, and an unavailable/revoked source failure. Per-chunk cancelling
// and staging-cleanup retry are covered by widget tests (not separately
// screenshotted). The BEFORE counterpart is `chat-file-390x844-before.png`
// (the same canonical file message had no card and no download affordance).
//
// From `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=CAPTURE_STAGE=after \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/A3/capture/download_card_capture_test.dart
import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/attachments/content_downloader.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/attachments/content_ref_download_card.dart';
import 'package:client_flutter/features/attachments/content_ref_file_actions.dart';
import 'package:client_flutter/net/content_download_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

ContentRefView _view() => ContentRefView.fromItem(
  MyAttachmentItem.fromJson(<String, Object?>{
    'refId': 'ref_row_01',
    'sourceKind': 'message',
    'sourceId': 'msg_row_1',
    'slot': 'attachment',
    'scopeId': 'conv_row_1',
    'attachmentId': 'att_row_1',
    'kind': 'file',
    'mime': 'application/pdf',
    'size': 8,
    'revision': 1,
    'contentVersion': 1,
    'createdAt': '2026-12-21T01:00:00.000000Z',
  }),
);

class _FakeSource implements ContentDownloadSource {
  _FakeSource(this.bytes, {this.chunkBytes = 4})
    : metadata = ContentDownloadMetadata(
        refId: 'ref_row_01',
        version: 1,
        mime: 'application/pdf',
        size: bytes.length,
        sha256: _hex(bytes),
        chunkBytes: chunkBytes,
        downloadOnly: false,
      );

  final Uint8List bytes;
  final int chunkBytes;
  final ContentDownloadMetadata metadata;
  final List<Completer<void>> gates = <Completer<void>>[];
  ContentDownloadException? metadataError;
  int chunkCalls = 0;

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) async {
    final error = metadataError;
    if (error != null) throw error;
    return metadata;
  }

  @override
  Future<ContentDownloadChunk> readChunk({
    required String refId,
    required ContentDownloadMetadata metadata,
    required int offset,
    required int length,
    HostReadCancellation? cancellation,
  }) async {
    chunkCalls++;
    if (gates.length >= chunkCalls) {
      await gates[chunkCalls - 1].future;
    }
    final data = Uint8List.fromList(bytes.sublist(offset, offset + length));
    return ContentDownloadChunk(
      version: metadata.version,
      sha256: metadata.sha256,
      offset: offset,
      length: length,
      bytes: data,
      chunkSha256: _hex(data),
    );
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

bool _textFound(String fragment) =>
    find.textContaining(fragment).evaluate().isNotEmpty;

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $reason');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _pumpCard(
  WidgetTester tester,
  ContentDownloader downloader,
) async {
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('download-card-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: Scaffold(
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                const Text('我的附件 · 下载卡状态'),
                const SizedBox(height: 12),
                ContentRefDownloadCard(
                  key: UniqueKey(),
                  view: _view(),
                  keyPrefix: 'file-ref_row_01',
                  downloader: downloader,
                  verify: (view, staged) async => ContentRefFileCheck.ok,
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _capture(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  await expectLater(
    find.byKey(const Key('download-card-evidence')),
    matchesGoldenFile(name),
  );
}

void main() {
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  late Directory temp;
  late Directory root;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('a3-capture-card');
    root = Directory(
      '${temp.path}${Platform.pathSeparator}content_refs',
    );
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  testWidgets('download card states 390x844 light', (tester) async {
    expect(stage, 'after');
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final source = _FakeSource(
      Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
    );
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acc_owner',
    );

    await _pumpCard(tester, downloader);
    await _capture(tester, 'download-card-idle-390x844-after.png');

    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _textFound('已下载并校验 8 B'),
      reason: 'verified download',
    );
    await _capture(tester, 'download-card-downloaded-390x844-after.png');

    // A second card whose source is already revoked: no fake success.
    final revoked = _FakeSource(
      Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
    )..metadataError = const ContentDownloadException(
        ContentDownloadFailure.revoked,
        'revoked',
      );
    final revokedDownloader = ContentDownloader(
      root: root,
      source: revoked,
      accountId: 'acc_owner',
    );
    await _pumpCard(tester, revokedDownloader);
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _textFound('附件已不可用'),
      reason: 'revoked failure',
    );
    await _capture(tester, 'download-card-failed-390x844-after.png');
  });
}
