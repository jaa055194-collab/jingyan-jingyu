import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/attachments/content_downloader.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/attachments/content_ref_download_card.dart';
import 'package:client_flutter/features/attachments/content_ref_file_actions.dart';
import 'package:client_flutter/features/attachments/my_attachments_controller.dart';
import 'package:client_flutter/features/attachments/my_attachments_screen.dart';
import 'package:client_flutter/net/content_download_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

MyAttachmentItem _fileItem({int size = 8}) =>
    MyAttachmentItem.fromJson(<String, Object?>{
      'refId': 'ref_row_01',
      'sourceKind': 'message',
      'sourceId': 'msg_row_1',
      'slot': 'attachment',
      'scopeId': 'conv_row_1',
      'attachmentId': 'att_row_1',
      'kind': 'file',
      'mime': 'application/pdf',
      'size': size,
      'revision': 1,
      'contentVersion': 1,
      'createdAt': '2026-12-21T01:00:00.000000Z',
    });

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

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
  int metadataCalls = 0;
  int chunkCalls = 0;

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) async {
    metadataCalls++;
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

class _PendingMetadataSource extends _FakeSource {
  _PendingMetadataSource() : super(Uint8List.fromList(<int>[1, 2, 3, 4]));

  final gate = Completer<ContentDownloadMetadata>();

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) => gate.future;
}

class _CardActions {
  final checks = <ContentRefFileCheck>[];
  ContentRefFileCheck checkResult = ContentRefFileCheck.ok;

  /// When set, the next verifier call returns this and clears it (used for the
  /// re-check that happens after the system picker returns). A queued list is
  /// consumed before [checkResult].
  ContentRefFileCheck? nextVerifyResult;
  final List<ContentRefFileCheck> verifyQueue = <ContentRefFileCheck>[];
  final saved = <String>[];
  final shared = <String>[];
  int saveCalls = 0;
  int shareCalls = 0;
  int pickerRechecks = 0;
  ContentRefFileActionResult? saveResult;
  ContentRefFileActionResult? shareResult;

  ContentRefFileVerifier get verify => (view, staged) async {
    final queued = verifyQueue.isEmpty ? null : verifyQueue.removeAt(0);
    final result = queued ?? nextVerifyResult ?? checkResult;
    nextVerifyResult = null;
    checks.add(result);
    // The verifier always sees the downloader's staged v<version>-<sha> file.
    expect(staged.isAbsolute, isTrue);
    expect(
      RegExp(r'^v[1-9][0-9]*-[0-9a-f]{64}$')
          .hasMatch(staged.uri.pathSegments.last),
      isTrue,
    );
    return result;
  };

  ContentRefFileSaver get save =>
      (
        view,
        staged, {
        Future<ContentRefFileCheck> Function()? verifyAfterPicker,
      }) async {
        saveCalls++;
        if (verifyAfterPicker != null) {
          pickerRechecks++;
          final after = await verifyAfterPicker();
          if (after != ContentRefFileCheck.ok) {
            return ContentRefFileActionResult.failed(
              after == ContentRefFileCheck.revoked
                  ? '来源已撤销或不可用，已取消保存并清理目标文件'
                  : '来源内容已更新，已取消保存并清理目标文件，请重新下载',
              sourceUnavailable: after == ContentRefFileCheck.revoked,
            );
          }
        }
        saved.add('${staged.path} ${view.suggestedFileName}');
        return saveResult ??
            ContentRefFileActionResult.saved(view.suggestedFileName, 8);
      };

  ContentRefFileSharer get share => (view, staged) async {
    shareCalls++;
    shared.add(view.suggestedFileName);
    return shareResult ??
        ContentRefFileActionResult.shared(view.suggestedFileName);
  };
}

MyAttachmentsController _controller(
  ContentDownloader downloader,
  _CardActions actions,
) => MyAttachmentsController(
  deps: MyAttachmentsControllerDeps(
    readAccess: () => ContentRefAccess.ready,
    loadPage: ({required limit, cursor, sourceKind, conversationId}) async =>
        MyAttachmentsPage(
          items: <MyAttachmentItem>[_fileItem()],
          nextCursor: null,
        ),
    downloader: () => downloader,
    verify: actions.verify,
    save: actions.save,
    share: actions.share,
  ),
);

Future<void> _pump(
  WidgetTester tester,
  MyAttachmentsController controller,
) async {
  tester.view.physicalSize = const Size(1100, 1500);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(home: MyAttachmentsScreen(controller: controller)),
  );
  await tester.pumpAndSettle();
}

bool _found(Key key) => find.byKey(key).evaluate().isNotEmpty;

bool _textFound(String fragment) =>
    find.textContaining(fragment).evaluate().isNotEmpty;

/// Lets the real file IO behind [ContentDownloader] finish inside the widget
/// test's fake-async zone: yield to the real event loop, then pump frames,
/// until [condition] holds.
Future<void> _waitFor(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<bool> _exists(WidgetTester tester, File file) async =>
    await tester.runAsync(file.exists) ?? false;

void main() {
  late Directory temp;
  late Directory root;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('a3-card-test');
    root = Directory('${temp.path}${Platform.pathSeparator}content_refs');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  ContentDownloader downloaderFor(_FakeSource source) =>
      ContentDownloader(root: root, source: source, accountId: 'acc_owner');

  ContentRefView view({int size = 8}) =>
      ContentRefView.fromItem(_fileItem(size: size));

  testWidgets('reduced motion keeps indeterminate download progress static', (
    tester,
  ) async {
    final source = _PendingMetadataSource();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: Scaffold(
          body: ContentRefDownloadCard(
            view: view(size: 0),
            keyPrefix: 'file-ref_row_01',
            downloader: downloaderFor(source),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(JyBusyIndicator), findsOneWidget);
    expect(find.byKey(const Key('file-ref_row_01-progress')), findsOneWidget);
  });

  testWidgets('disconnected file card explains why download is unavailable', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContentRefDownloadCard(
            view: view(),
            keyPrefix: 'file-ref_row_01',
            downloader: null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('当前会话不可下载'), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('file-ref_row_01-download')),
    );
    expect(button.onPressed, isNotNull);
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('file-ref_row_01-failure')), findsOneWidget);
    expect(find.byKey(const Key('file-ref_row_01-retry')), findsOneWidget);
  });

  testWidgets('download completion and failure are live regions', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    Future<void> pumpCard(ContentDownloader downloader) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ContentRefDownloadCard(
              key: ObjectKey(downloader),
              view: view(),
              keyPrefix: 'file-ref_row_01',
              downloader: downloader,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final source = _FakeSource(Uint8List.fromList(<int>[1, 2, 3, 4]));
    await pumpCard(downloaderFor(source));
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _found(const Key('file-ref_row_01-downloaded')),
      reason: 'download to complete',
    );
    expect(
      tester.getSemantics(find.byKey(const Key('file-ref_row_01-downloaded'))),
      isSemantics(isLiveRegion: true),
    );

    final revoked = _FakeSource(Uint8List.fromList(<int>[1, 2, 3, 4]))
      ..metadataError = const ContentDownloadException(
        ContentDownloadFailure.revoked,
        'revoked',
      );
    await pumpCard(downloaderFor(revoked));
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _found(const Key('file-ref_row_01-failure')),
      reason: 'revoked failure',
    );
    expect(
      tester.getSemantics(find.byKey(const Key('file-ref_row_01-failure'))),
      isSemantics(isLiveRegion: true),
    );
    semantics.dispose();
  });

  testWidgets('download verifies bytes, then save and share work', (
    tester,
  ) async {
    final source = _FakeSource(
      Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
    );
    final actions = _CardActions();
    final downloader = downloaderFor(source);
    await _pump(tester, _controller(downloader, actions));

    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _found(const Key('file-ref_row_01-downloaded')),
      reason: 'download to complete',
    );

    expect(source.metadataCalls, 1);
    expect(source.chunkCalls, 2);
    expect(find.byKey(const Key('file-ref_row_01-downloaded')), findsOneWidget);
    expect(find.textContaining('已下载并校验 8 B'), findsOneWidget);
    final staged = File(
      '${root.path}${Platform.pathSeparator}acc_owner${Platform.pathSeparator}ref_row_01${Platform.pathSeparator}v1-${_hex(source.bytes)}',
    );
    expect(await _exists(tester, staged), isTrue);

    await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
    await _waitFor(
      tester,
      () => actions.saveCalls == 1 && _textFound('已保存'),
      reason: 'save result',
    );
    expect(actions.saveCalls, 1);
    expect(actions.saved.single, contains('文件-f_row_01.pdf'));
    expect(find.textContaining('已保存'), findsOneWidget);

    await tester.tap(find.byKey(const Key('file-ref_row_01-share')));
    await _waitFor(
      tester,
      () => actions.shareCalls == 1 && _textFound('已打开系统分享面板'),
      reason: 'share result',
    );
    expect(actions.shareCalls, 1);
    expect(find.textContaining('已打开系统分享面板'), findsOneWidget);
    expect(actions.checks, [
      ContentRefFileCheck.ok,
      ContentRefFileCheck.ok,
      ContentRefFileCheck.ok,
    ]);
    // The verified staged file is untouched after save/share.
    expect(await _exists(tester, staged), isTrue);
  });

  testWidgets(
    'shows real per-chunk progress, cancels with staging cleanup, retries',
    (tester) async {
      final source = _FakeSource(
        Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
      );
      source.gates.addAll(<Completer<void>>[
        Completer<void>(),
        Completer<void>(),
      ]);
      final actions = _CardActions();
      final downloader = downloaderFor(source);
      await _pump(tester, _controller(downloader, actions));

      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () =>
            _found(const Key('file-ref_row_01-progress')) &&
            _textFound('正在下载 0 B / 8 B'),
        reason: 'initial progress',
      );
      expect(find.byKey(const Key('file-ref_row_01-progress')), findsOneWidget);
      expect(find.textContaining('正在下载 0 B / 8 B'), findsOneWidget);

      source.gates[0].complete();
      await _waitFor(
        tester,
        () => _textFound('正在下载 4 B / 8 B'),
        reason: 'first chunk progress',
      );
      expect(find.textContaining('正在下载 4 B / 8 B'), findsOneWidget);

      final refDir = Directory(
        '${root.path}${Platform.pathSeparator}acc_owner${Platform.pathSeparator}ref_row_01',
      );
      await tester.tap(find.byKey(const Key('file-ref_row_01-cancel')));
      source.gates[1].complete();
      await _waitFor(
        tester,
        () => _textFound('已取消下载') && !refDir.existsSync(),
        reason: 'cancel cleanup',
      );
      expect(find.textContaining('已取消下载'), findsOneWidget);
      expect(find.byKey(const Key('file-ref_row_01-download')), findsOneWidget);
      // Cancellation removed the reference's staging directory.
      expect(await tester.runAsync(refDir.exists), isFalse);

      // Retry after cleanup: a fresh download completes and can be saved.
      source.gates.clear();
      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () => _found(const Key('file-ref_row_01-downloaded')),
        reason: 'retry download',
      );
      expect(
        find.byKey(const Key('file-ref_row_01-downloaded')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
      await _waitFor(
        tester,
        () => actions.saveCalls == 1 && _textFound('已保存'),
        reason: 'save after retry',
      );
      expect(actions.saveCalls, 1);
    },
  );

  testWidgets('revoked source shows an honest placeholder and offers retry', (
    tester,
  ) async {
    final source = _FakeSource(Uint8List.fromList(<int>[1, 2, 3, 4]))
      ..metadataError = const ContentDownloadException(
        ContentDownloadFailure.revoked,
        'revoked',
      );
    final actions = _CardActions();
    await _pump(tester, _controller(downloaderFor(source), actions));

    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _textFound('附件已不可用'),
      reason: 'revoked placeholder and refresh',
    );

    // The revoked source is reported honestly and the row is re-read; no save
    // or stale downloaded state is offered. A fresh attempt starts from download.
    expect(find.textContaining('附件已不可用'), findsWidgets);
    expect(find.byKey(const Key('file-ref_row_01-save')), findsNothing);
    expect(find.byKey(const Key('file-ref_row_01-downloaded')), findsNothing);
    expect(find.byKey(const Key('file-ref_row_01-download')), findsOneWidget);

    source.metadataError = null;
    await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
    await _waitFor(
      tester,
      () => _found(const Key('file-ref_row_01-downloaded')),
      reason: 'retry success',
    );
    expect(find.byKey(const Key('file-ref_row_01-downloaded')), findsOneWidget);
  });

  testWidgets(
    'stale staging is deleted on a changed source; revoked denies save',
    (tester) async {
      final source = _FakeSource(
        Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
      );
      final actions = _CardActions();
      final downloader = downloaderFor(source);
      await _pump(tester, _controller(downloader, actions));
      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () => _found(const Key('file-ref_row_01-downloaded')),
        reason: 'initial download',
      );

      final staged = File(
        '${root.path}${Platform.pathSeparator}acc_owner${Platform.pathSeparator}ref_row_01${Platform.pathSeparator}v1-${_hex(source.bytes)}',
      );
      expect(await _exists(tester, staged), isTrue);

      actions.checkResult = ContentRefFileCheck.changed;
      await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
      await _waitFor(
        tester,
        () => _textFound('来源内容已更新'),
        reason: 'stale notice',
      );
      expect(actions.saveCalls, 0);
      expect(await _exists(tester, staged), isFalse);
      expect(find.textContaining('来源内容已更新'), findsOneWidget);

      // Re-download, then a revoked source cannot be shared either.
      await tester.tap(find.byKey(const Key('file-ref_row_01-retry')));
      await _waitFor(
        tester,
        () =>
            _found(const Key('file-ref_row_01-downloaded')) &&
            staged.existsSync(),
        reason: 'fresh download',
      );
      expect(await _exists(tester, staged), isTrue);
      actions.checkResult = ContentRefFileCheck.revoked;
      await tester.tap(find.byKey(const Key('file-ref_row_01-share')));
      await _waitFor(
        tester,
        () => _textFound('附件已不可用') && !staged.existsSync(),
        reason: 'revoked share cleanup and refresh',
      );
      expect(actions.shareCalls, 0);
      expect(await _exists(tester, staged), isFalse);
      expect(find.textContaining('附件已不可用'), findsWidgets);
      expect(find.byKey(const Key('file-ref_row_01-share')), findsNothing);
    },
  );

  testWidgets(
    'offline verification keeps verified staging; save failure keeps the card ready',
    (tester) async {
      final source = _FakeSource(
        Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
      );
      final actions = _CardActions();
      await _pump(tester, _controller(downloaderFor(source), actions));
      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () => _found(const Key('file-ref_row_01-downloaded')),
        reason: 'download for offline checks',
      );

      actions.checkResult = ContentRefFileCheck.offline;
      await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
      await _waitFor(
        tester,
        () => _textFound('当前离线或宿主暂不可用'),
        reason: 'offline notice',
      );
      expect(actions.saveCalls, 0);
      expect(find.textContaining('当前离线或宿主暂不可用'), findsOneWidget);
      expect(
        find.byKey(const Key('file-ref_row_01-downloaded')),
        findsOneWidget,
      );

      actions.checkResult = ContentRefFileCheck.ok;
      actions.saveResult = ContentRefFileActionResult.failed('保存失败，请重试');
      await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
      await _waitFor(
        tester,
        () => actions.saveCalls == 1 && _textFound('保存失败，请重试'),
        reason: 'save failure notice',
      );
      expect(actions.saveCalls, 1);
      expect(find.text('保存失败，请重试'), findsOneWidget);
      expect(
        find.byKey(const Key('file-ref_row_01-downloaded')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('file-ref_row_01-share')), findsOneWidget);
    },
  );

  testWidgets(
    'revoked after download but before share: never shares, deletes staging, clears cache and refreshes',
    (tester) async {
      final source = _FakeSource(
        Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
      );
      final actions = _CardActions();
      await _pump(tester, _controller(downloaderFor(source), actions));
      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () => _found(const Key('file-ref_row_01-downloaded')),
        reason: 'download before revocation',
      );
      final staged = File(
        '${root.path}${Platform.pathSeparator}acc_owner${Platform.pathSeparator}ref_row_01${Platform.pathSeparator}v1-${_hex(source.bytes)}',
      );
      expect(await _exists(tester, staged), isTrue);

      actions.nextVerifyResult = ContentRefFileCheck.revoked;
      await tester.tap(find.byKey(const Key('file-ref_row_01-share')));
      await _waitFor(
        tester,
        () =>
            actions.shareCalls == 0 &&
            _textFound('附件已不可用') &&
            !staged.existsSync(),
        reason: 'revoked share refusal and cleanup',
      );
      expect(actions.shareCalls, 0);
      expect(actions.shared, isEmpty);
      expect(actions.checks.last, ContentRefFileCheck.revoked);
      expect(await _exists(tester, staged), isFalse);
      // The list row reports the honest unavailable state and refreshes; no
      // stale download/share button remains after the reload settles.
      await _waitFor(
        tester,
        () => !_found(const Key('file-ref_row_01-share')),
        reason: 'reload after unavailable download',
      );
      expect(find.byKey(const Key('file-ref_row_01-downloaded')), findsNothing);
    },
  );

  testWidgets(
    'picker-return re-check sees revocation: save aborts before copy and reports unavailable',
    (tester) async {
      final source = _FakeSource(
        Uint8List.fromList(List<int>.generate(8, (i) => i + 1)),
      );
      final actions = _CardActions();
      await _pump(tester, _controller(downloaderFor(source), actions));
      await tester.tap(find.byKey(const Key('file-ref_row_01-download')));
      await _waitFor(
        tester,
        () => _found(const Key('file-ref_row_01-downloaded')),
        reason: 'download before picker recheck',
      );

      actions.verifyQueue.addAll(<ContentRefFileCheck>[
        ContentRefFileCheck.ok,
        ContentRefFileCheck.revoked,
      ]);
      await tester.tap(find.byKey(const Key('file-ref_row_01-save')));
      await _waitFor(
        tester,
        () =>
            actions.saveCalls == 1 &&
            actions.pickerRechecks == 1 &&
            _textFound('附件已不可用'),
        reason: 'picker-return refusal',
      );
      expect(actions.saveCalls, 1);
      expect(actions.pickerRechecks, 1);
      expect(actions.checks, [
        ContentRefFileCheck.ok,
        ContentRefFileCheck.revoked,
      ]);
      expect(
        actions.saved,
        isEmpty,
      ); // The saver refused after the picker returned.
    },
  );
}
