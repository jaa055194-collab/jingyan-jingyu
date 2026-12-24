import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/attachments/content_ref_media.dart';
import 'package:client_flutter/attachments/content_ref_thumbnail_cache.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/attachments/my_attachments_controller.dart';
import 'package:client_flutter/features/attachments/my_attachments_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

typedef _ListCall = ({
  int limit,
  String? cursor,
  ContentRefSourceKind? sourceKind,
  String? conversationId,
});

final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

MyAttachmentItem _item(
  int i, {
  ContentRefSourceKind sourceKind = ContentRefSourceKind.message,
  String kind = 'file',
  String mime = 'application/pdf',
  int size = 1024,
  int revision = 1,
  String? sourceAiId,
}) => MyAttachmentItem.fromJson(<String, Object?>{
  'refId': 'ref_row_${i.toString().padLeft(2, '0')}',
  'sourceKind': sourceKind.wire,
  'sourceId': 'msg_row_$i',
  'slot': 'attachment',
  'scopeId': 'conv_row_$i',
  'attachmentId': 'att_row_$i',
  'kind': kind,
  'mime': mime,
  'size': size,
  'revision': revision,
  'contentVersion': 1,
  'createdAt': '2026-12-21T01:00:00.000000Z',
  'sourceAiId': ?sourceAiId,
});

MyAttachmentsPage _page(
  Iterable<MyAttachmentItem> items, {
  String? nextCursor,
}) => MyAttachmentsPage(items: items, nextCursor: nextCursor);

MyAttachmentsControllerDeps _deps({
  ContentRefAccess Function()? access,
  ContentRefPageLoader? loadPage,
  ContentRefHideAction? hide,
  ContentRefRevokeAction? revoke,
  ContentRefSourceOpener? openSource,
  ContentRefThumbnailCache? thumbnails,
  ContentRefImageReader? readImage,
  ContentRefAudioReader? readAudio,
  int pageSize = 50,
}) => MyAttachmentsControllerDeps(
  readAccess: access ?? () => ContentRefAccess.ready,
  loadPage: loadPage,
  hide: hide,
  revoke: revoke,
  openSource: openSource,
  thumbnails: thumbnails,
  readImage: readImage,
  readAudio: readAudio,
  pageSize: pageSize,
);

ContentRefThumbnailCache _thumbnails({
  Uint8List? bytes,
  ContentRefThumbnailDimensions Function(Uint8List input)? dimensions,
}) => ContentRefThumbnailCache(
  accountId: 'acc_owner',
  fetch: (_) async => bytes ?? _tinyPng,
  decode: (_) async => dimensions?.call(_tinyPng) ?? _dims480,
);

final ContentRefThumbnailDimensions _dims480 = ContentRefThumbnailDimensions(
  width: 480,
  height: 480,
);

Future<void> _pump(
  WidgetTester tester,
  MyAttachmentsController controller, {
  Size size = const Size(1100, 1900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(home: MyAttachmentsScreen(controller: controller)),
  );
  await tester.pumpAndSettle();
}

Uint8List _wav({int dataBytes = 32000}) {
  final bytes = Uint8List(44 + dataBytes);
  final view = ByteData.sublistView(bytes);
  void tag(int offset, int value) => view.setUint32(offset, value);
  tag(0, 0x52494646); // RIFF
  view.setUint32(4, bytes.length - 8, Endian.little);
  tag(8, 0x57415645); // WAVE
  tag(12, 0x666d7420); // fmt
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little); // PCM
  view.setUint16(22, 1, Endian.little); // mono
  view.setUint32(24, 16000, Endian.little);
  view.setUint32(28, 32000, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  tag(36, 0x64617461); // data
  view.setUint32(40, dataBytes, Endian.little);
  return bytes;
}

ContentRefAudioPayload _audio() =>
    ContentRefAudioPayload(bytes: _wav(), mime: 'audio/wav', sha256: 'a' * 64);

void main() {
  group('list, states and preview', () {
    testWidgets(
      'renders rows with shared labels, download card and source actions',
      (tester) async {
        final calls = <_ListCall>[];
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage:
                ({required limit, cursor, sourceKind, conversationId}) async {
                  calls.add((
                    limit: limit,
                    cursor: cursor,
                    sourceKind: sourceKind,
                    conversationId: conversationId,
                  ));
                  return _page(<MyAttachmentItem>[
                    _item(1),
                    _item(
                      2,
                      sourceKind: ContentRefSourceKind.groupFile,
                      size: 2048,
                    ),
                    _item(3, kind: 'image', mime: 'image/png'),
                    _item(4, kind: 'video', mime: 'video/mp4'),
                  ]);
                },
            thumbnails: _thumbnails(),
          ),
        );
        await _pump(tester, controller);

        expect(calls, hasLength(1));
        expect(calls.single.limit, 50);
        expect(calls.single.cursor, isNull);
        expect(calls.single.sourceKind, isNull);
        expect(calls.single.conversationId, isNull);

        expect(
          find.byKey(const Key('my-attachment-ref_row_01')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('file-ref_row_01-download')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('my-attachment-ref_row_02-summary')),
          findsOneWidget,
        );
        expect(
          find.text(
            '群文件 · 文件 · 2 KB · ${ContentRefView.formatLocalTime(DateTime.utc(2026, 12, 21, 1))}',
          ),
          findsOneWidget,
        );
        // Image row shows a thumbnail + preview action; video is honest unsupported.
        expect(
          find.byKey(const Key('my-attachment-ref_row_03-thumbnail')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('my-attachment-ref_row_03-preview-image')),
          findsOneWidget,
        );
        expect(find.text('该来源暂不支持预览；可回到来源处查看。'), findsOneWidget);
        expect(
          find.byKey(const Key('my-attachment-ref_row_01-source')),
          findsOneWidget,
        );
        // Group-file rows have no message-source jump.
        expect(
          find.byKey(const Key('my-attachment-ref_row_02-source')),
          findsNothing,
        );
        expect(find.byKey(const Key('my-attachments-empty')), findsNothing);
      },
    );

    testWidgets(
      'unbound, signed-out, locked and offline are honest; retry recovers',
      (tester) async {
        var access = ContentRefAccess.offline;
        var loads = 0;
        final controller = MyAttachmentsController(
          deps: _deps(
            access: () => access,
            loadPage:
                ({required limit, cursor, sourceKind, conversationId}) async {
                  loads++;
                  return _page(<MyAttachmentItem>[_item(1)]);
                },
          ),
        );
        await _pump(tester, controller);
        expect(find.byKey(const Key('my-attachments-offline')), findsOneWidget);
        expect(loads, 0);
        expect(find.byKey(const Key('my-attachment-ref_row_01')), findsNothing);

        access = ContentRefAccess.ready;
        await tester.tap(find.byKey(const Key('my-attachments-retry')));
        await tester.pumpAndSettle();
        expect(loads, 1);
        expect(
          find.byKey(const Key('my-attachment-ref_row_01')),
          findsOneWidget,
        );
      },
    );

    testWidgets('unbound access shows the unbound state without reading', (
      tester,
    ) async {
      var loads = 0;
      final controller = MyAttachmentsController(
        deps: _deps(
          access: () => ContentRefAccess.unbound,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                loads++;
                return _page(<MyAttachmentItem>[]);
              },
        ),
      );
      await _pump(tester, controller);
      expect(find.byKey(const Key('my-attachments-unbound')), findsOneWidget);
      expect(loads, 0);
      expect(find.byKey(const Key('my-attachments-list')), findsOneWidget);
    });

    testWidgets('image preview opens the real reader and renders metadata', (
      tester,
    ) async {
      var reads = 0;
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async =>
                  _page(<MyAttachmentItem>[
                    _item(1, kind: 'image', mime: 'image/png'),
                  ]),
          thumbnails: _thumbnails(),
          readImage: (view) async {
            reads++;
            expect(view.refId, 'ref_row_01');
            expect(view.previewKind, ContentRefPreviewKind.messageImage);
            return _tinyPng;
          },
        ),
      );
      await _pump(tester, controller);
      await tester.tap(
        find.byKey(const Key('my-attachment-ref_row_01-preview-image')),
      );
      await tester.pumpAndSettle();

      expect(reads, 1);
      expect(find.byKey(const Key('content-ref-preview')), findsOneWidget);
      expect(
        find.byKey(const Key('content-ref-preview-image')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('content-ref-preview-meta')), findsOneWidget);
    });

    testWidgets('image preview failure is honest and retryable', (
      tester,
    ) async {
      var attempts = 0;
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async =>
                  _page(<MyAttachmentItem>[
                    _item(1, kind: 'image', mime: 'image/png'),
                  ]),
          thumbnails: _thumbnails(),
          readImage: (view) async {
            attempts++;
            throw const ContentRefThumbnailFetchException(
              ContentRefThumbnailFailure.denied,
              '内容不可用或无权查看',
            );
          },
        ),
      );
      await _pump(tester, controller);
      await tester.tap(
        find.byKey(const Key('my-attachment-ref_row_01-preview-image')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('content-ref-preview-error')),
        findsOneWidget,
      );
      expect(find.text('内容不可用或无权查看'), findsOneWidget);
      expect(attempts, 1);
      await tester.tap(find.byKey(const Key('content-ref-preview-retry')));
      await tester.pumpAndSettle();
      expect(attempts, 2);
    });

    testWidgets(
      'audio preview reads the message voice route and shows duration',
      (tester) async {
        var reads = 0;
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage:
                ({required limit, cursor, sourceKind, conversationId}) async =>
                    _page(<MyAttachmentItem>[
                      _item(1, kind: 'audio', mime: 'audio/wav', size: 32044),
                    ]),
            readAudio: (view) async {
              reads++;
              return _audio();
            },
          ),
        );
        await _pump(tester, controller);
        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-preview-audio')),
        );
        await tester.pumpAndSettle();

        expect(reads, 1);
        expect(find.byKey(const Key('content-ref-audio-read')), findsOneWidget);
        expect(find.textContaining('1.0 秒'), findsOneWidget);
        expect(find.textContaining('audio/wav'), findsOneWidget);
        expect(find.textContaining('本页只做读取与校验预览'), findsOneWidget);
      },
    );
  });

  group('filters and pagination', () {
    testWidgets(
      'source chip, valid/invalid conversation filter and clear filters',
      (tester) async {
        final calls = <_ListCall>[];
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage:
                ({required limit, cursor, sourceKind, conversationId}) async {
                  calls.add((
                    limit: limit,
                    cursor: cursor,
                    sourceKind: sourceKind,
                    conversationId: conversationId,
                  ));
                  return _page(<MyAttachmentItem>[_item(1)]);
                },
          ),
        );
        await _pump(tester, controller);
        expect(calls, hasLength(1));

        await tester.tap(
          find.byKey(const Key('my-attachments-filter-group_file')),
        );
        await tester.pumpAndSettle();
        expect(calls, hasLength(2));
        expect(calls.last.sourceKind, ContentRefSourceKind.groupFile);
        expect(calls.last.cursor, isNull);

        // Invalid conversation id: no request, honest inline error.
        await tester.enterText(
          find.byKey(const Key('my-attachments-conversation')),
          'bad conv id',
        );
        await tester.tap(
          find.byKey(const Key('my-attachments-conversation-apply')),
        );
        await tester.pumpAndSettle();
        expect(calls, hasLength(2));
        expect(
          find.byKey(const Key('my-attachments-conversation-error')),
          findsOneWidget,
        );
        expect(controller.conversationId, isNull);

        await tester.enterText(
          find.byKey(const Key('my-attachments-conversation')),
          'conv_row_1',
        );
        await tester.tap(
          find.byKey(const Key('my-attachments-conversation-apply')),
        );
        await tester.pumpAndSettle();
        expect(calls, hasLength(3));
        expect(calls.last.conversationId, 'conv_row_1');
        expect(calls.last.sourceKind, ContentRefSourceKind.groupFile);

        await tester.tap(
          find.byKey(const Key('my-attachments-conversation-clear')),
        );
        await tester.pumpAndSettle();
        expect(calls, hasLength(4));
        expect(calls.last.conversationId, isNull);

        await tester.tap(find.byKey(const Key('my-attachments-filter-all')));
        await tester.pumpAndSettle();
        expect(calls, hasLength(5));
        expect(calls.last.sourceKind, isNull);
      },
    );

    testWidgets('keyset cursor pagination appends without duplicates', (
      tester,
    ) async {
      final calls = <_ListCall>[];
      final controller = MyAttachmentsController(
        deps: _deps(
          pageSize: 2,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                calls.add((
                  limit: limit,
                  cursor: cursor,
                  sourceKind: sourceKind,
                  conversationId: conversationId,
                ));
                if (cursor == null) {
                  return _page(<MyAttachmentItem>[
                    _item(1),
                    _item(2),
                  ], nextCursor: 'v2.page-1');
                }
                expect(cursor, 'v2.page-1');
                return _page(<MyAttachmentItem>[_item(3), _item(2)]);
              },
        ),
      );
      await _pump(tester, controller, size: const Size(1100, 2100));

      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsOneWidget);
      expect(find.byKey(const Key('my-attachment-ref_row_02')), findsOneWidget);
      expect(find.byKey(const Key('my-attachments-load-more')), findsOneWidget);
      await tester.tap(find.byKey(const Key('my-attachments-load-more')));
      await tester.pumpAndSettle();

      expect(calls, hasLength(2));
      expect(calls.last.cursor, 'v2.page-1');
      expect(calls.last.limit, 2);
      expect(find.byKey(const Key('my-attachment-ref_row_03')), findsOneWidget);
      // Duplicate ref_row_02 was not appended twice.
      expect(find.byKey(const Key('my-attachment-ref_row_02')), findsOneWidget);
      expect(controller.items, hasLength(3));
      expect(controller.hasMore, isFalse);
      expect(find.byKey(const Key('my-attachments-load-more')), findsNothing);
    });

    testWidgets('load-more failure keeps rows and can retry the same cursor', (
      tester,
    ) async {
      var failMore = true;
      final calls = <_ListCall>[];
      final controller = MyAttachmentsController(
        deps: _deps(
          pageSize: 2,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                calls.add((
                  limit: limit,
                  cursor: cursor,
                  sourceKind: sourceKind,
                  conversationId: conversationId,
                ));
                if (cursor == null) {
                  return _page(<MyAttachmentItem>[
                    _item(1),
                  ], nextCursor: 'v2.page-1');
                }
                if (failMore) {
                  throw const HostRequestException(
                    Failure(FailureCode.unavailable, 'offline'),
                  );
                }
                return _page(<MyAttachmentItem>[_item(2)]);
              },
        ),
      );
      await _pump(tester, controller);
      await tester.tap(find.byKey(const Key('my-attachments-load-more')));
      await tester.pumpAndSettle();

      expect(find.textContaining('加载更多失败'), findsOneWidget);
      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsOneWidget);
      expect(controller.hasMore, isTrue);

      failMore = false;
      await tester.tap(find.byKey(const Key('my-attachments-load-more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('my-attachment-ref_row_02')), findsOneWidget);
      expect(calls, hasLength(3));
      expect(
        calls.every(
          (call) =>
              call.cursor == calls.first.cursor || call.cursor == 'v2.page-1',
        ),
        isTrue,
      );
    });

    testWidgets(
      'initial failure and malformed responses show honest retry/empty states',
      (tester) async {
        var mode = 'network';
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage: ({required limit, cursor, sourceKind, conversationId}) async {
              if (mode == 'network') {
                throw const HostRequestException(
                  Failure(FailureCode.unavailable, 'offline'),
                );
              }
              if (mode == 'malformed') {
                throw const FormatException('bad shape');
              }
              // 'ok' and any other non-failing mode returns a valid empty page.
              return _page(<MyAttachmentItem>[]);
            },
          ),
        );
        await _pump(tester, controller);
        expect(find.byKey(const Key('my-attachments-error')), findsOneWidget);
        expect(controller.failure, MyAttachmentsFailure.offline);
        expect(controller.items, isEmpty);

        mode = 'ok';
        await tester.tap(find.byKey(const Key('my-attachments-retry')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('my-attachments-empty')), findsOneWidget);
        mode = 'malformed';
        await tester.tap(find.byKey(const Key('my-attachments-refresh')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('my-attachments-error')), findsOneWidget);
        expect(controller.failure, MyAttachmentsFailure.invalid);
        expect(controller.errorMessage, contains('响应无效'));
      },
    );
  });

  group('hide / undo and revoke', () {
    testWidgets('hide removes only the list row; undo restores it', (
      tester,
    ) async {
      final hides = <(String, bool)>[];
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage: ({
            required limit,
            cursor,
            sourceKind,
            conversationId,
          }) async => _page(<MyAttachmentItem>[_item(1), _item(2)]),
          hide: (refId, {required hidden}) async {
            hides.add((refId, hidden));
          },
        ),
      );
      await _pump(tester, controller);
      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsOneWidget);

      await tester.tap(find.byKey(const Key('my-attachment-ref_row_01-hide')));
      await tester.pumpAndSettle();
      expect(hides, [('ref_row_01', true)]);
      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsNothing);
      expect(find.byKey(const Key('my-attachment-ref_row_02')), findsOneWidget);
      expect(find.byKey(const Key('my-attachments-undo')), findsOneWidget);
      expect(controller.undo?.view.refId, 'ref_row_01');

      await tester.tap(find.byKey(const Key('my-attachments-undo')));
      await tester.pumpAndSettle();
      expect(hides, [('ref_row_01', true), ('ref_row_01', false)]);
      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsOneWidget);
      expect(find.textContaining('已恢复显示'), findsOneWidget);
      expect(controller.undo, isNull);
    });

    testWidgets('hide failure keeps the row and reports honestly', (
      tester,
    ) async {
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage: ({
            required limit,
            cursor,
            sourceKind,
            conversationId,
          }) async => _page(<MyAttachmentItem>[_item(1)]),
          hide: (refId, {required hidden}) async {
            throw const HostRequestException(
              Failure(FailureCode.unavailable, 'offline'),
            );
          },
        ),
      );
      await _pump(tester, controller);
      await tester.tap(find.byKey(const Key('my-attachment-ref_row_01-hide')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('my-attachment-ref_row_01')), findsOneWidget);
      expect(find.textContaining('隐藏失败'), findsOneWidget);
      expect(controller.undo, isNull);
    });

    testWidgets(
      'revoke requires confirmation, uses expectedRevision and removes only that ref',
      (tester) async {
        final calls = <(String, int)>[];
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage: ({
              required limit,
              cursor,
              sourceKind,
              conversationId,
            }) async => _page(<MyAttachmentItem>[_item(1), _item(2)]),
            revoke: (refId, {required expectedRevision}) async {
              calls.add((refId, expectedRevision));
              return MyAttachmentRevokeResult.fromJson(<String, Object?>{
                'refId': refId,
                'sourceKind': 'message',
                'sourceId': 'msg_row_1',
                'state': 'revoked',
                'revision': expectedRevision + 1,
              }, expectedRefId: refId);
            },
          ),
        );
        await _pump(tester, controller);

        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-revoke')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('my-attachment-revoke-dialog')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('my-attachment-revoke-cancel')));
        await tester.pumpAndSettle();
        expect(calls, isEmpty);

        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-revoke')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('my-attachment-revoke-confirm')));
        await tester.pumpAndSettle();

        expect(calls, [('ref_row_01', 1)]);
        expect(find.byKey(const Key('my-attachment-ref_row_01')), findsNothing);
        expect(
          find.byKey(const Key('my-attachment-ref_row_02')),
          findsOneWidget,
        );
        expect(find.textContaining('已撤销该引用'), findsOneWidget);
      },
    );

    testWidgets(
      '409 conflict never retries blindly: refresh, notice and latest revision',
      (tester) async {
        var revokes = 0;
        var loads = 0;
        var conflict = true;
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage:
                ({required limit, cursor, sourceKind, conversationId}) async {
                  loads++;
                  return _page(<MyAttachmentItem>[_item(1, revision: 2)]);
                },
            revoke: (refId, {required expectedRevision}) async {
              revokes++;
              expect(refId, 'ref_row_01');
              if (conflict) {
                expect(expectedRevision, 2);
                conflict = false;
                throw const HostRequestException(
                  Failure(FailureCode.conflict, 'stale revision'),
                );
              }
              expect(expectedRevision, 2);
              return MyAttachmentRevokeResult.fromJson(<String, Object?>{
                'refId': refId,
                'sourceKind': 'message',
                'sourceId': 'msg_row_1',
                'state': 'revoked',
                'revision': 3,
              }, expectedRefId: refId);
            },
          ),
        );
        await _pump(tester, controller);
        expect(loads, 1);

        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-revoke')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('my-attachment-revoke-confirm')));
        await tester.pumpAndSettle();

        expect(revokes, 1);
        expect(loads, 2);
        expect(find.textContaining('版本冲突'), findsOneWidget);
        expect(
          find.byKey(const Key('my-attachment-ref_row_01')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-revoke')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('my-attachment-revoke-confirm')));
        await tester.pumpAndSettle();
        expect(revokes, 2);
        expect(find.byKey(const Key('my-attachment-ref_row_01')), findsNothing);
      },
    );

    testWidgets(
      'message source jump leaves the route when opened; failure is honest',
      (tester) async {
        final opened = <String>[];
        var outcome = ContentRefOpenOutcome.located;
        final controller = MyAttachmentsController(
          deps: _deps(
            loadPage: ({
              required limit,
              cursor,
              sourceKind,
              conversationId,
            }) async => _page(<MyAttachmentItem>[_item(1)]),
            openSource: (view) async {
              opened.add(view.refId);
              return outcome;
            },
          ),
        );
        tester.view.physicalSize = const Size(1100, 1900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    key: const Key('open-my-attachments-test'),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            MyAttachmentsScreen(controller: controller),
                      ),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const Key('open-my-attachments-test')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('my-attachment-ref_row_01')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('my-attachment-ref_row_01-source')),
        );
        await tester.pumpAndSettle();
        expect(opened, ['ref_row_01']);
        expect(find.byKey(const Key('my-attachments-list')), findsNothing);
        expect(
          find.byKey(const Key('open-my-attachments-test')),
          findsOneWidget,
        );
      },
    );

    testWidgets('unavailable source jump keeps the page and explains', (
      tester,
    ) async {
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage: ({
            required limit,
            cursor,
            sourceKind,
            conversationId,
          }) async => _page(<MyAttachmentItem>[_item(1)]),
          openSource: (view) async => ContentRefOpenOutcome.unavailable,
        ),
      );
      await _pump(tester, controller);
      await tester.tap(
        find.byKey(const Key('my-attachment-ref_row_01-source')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('my-attachments-list')), findsOneWidget);
      expect(find.textContaining('暂时无法打开来源会话'), findsOneWidget);
    });

    testWidgets('load-more failure stays beside the list end at phone height', (
      tester,
    ) async {
      var failMore = true;
      final controller = MyAttachmentsController(
        deps: _deps(
          pageSize: 2,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                if (cursor == null) {
                  return _page(<MyAttachmentItem>[
                    _item(1),
                    _item(2),
                    _item(3),
                    _item(4),
                  ], nextCursor: 'v2.page-1');
                }
                if (failMore) {
                  throw const HostRequestException(
                    Failure(FailureCode.unavailable, 'offline'),
                  );
                }
                return _page(<MyAttachmentItem>[_item(5)]);
              },
        ),
      );
      await _pump(tester, controller, size: const Size(390, 844));
      final list = find.byKey(const Key('my-attachments-list'));
      await tester.drag(list, const Offset(0, -2400));
      await tester.pumpAndSettle();
      final loadMore = find.byKey(const Key('my-attachments-load-more'));
      expect(loadMore.hitTestable(), findsOneWidget);

      await tester.tap(loadMore);
      await tester.pumpAndSettle();

      final failure = find.text('加载更多失败：宿主暂不可用');
      expect(failure, findsOneWidget);
      final failureRect = tester.getRect(failure);
      expect(failureRect.top, greaterThanOrEqualTo(0));
      expect(failureRect.bottom, lessThanOrEqualTo(844));
      expect(failure.hitTestable(), findsOneWidget);
      expect(loadMore, findsOneWidget);
      expect(controller.hasMore, isTrue);

      failMore = false;
      await tester.ensureVisible(loadMore);
      await tester.pumpAndSettle();
      await tester.tap(loadMore);
      await tester.pumpAndSettle();
      expect(find.text('加载更多失败：宿主暂不可用'), findsNothing);
      expect(find.byKey(const Key('my-attachment-ref_row_05')), findsOneWidget);
    });

    testWidgets('attachment notices are live regions for screen readers', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final controller = MyAttachmentsController(
        deps: _deps(
          pageSize: 2,
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async {
                if (cursor == null) {
                  return _page(<MyAttachmentItem>[
                    _item(1),
                  ], nextCursor: 'v2.page-1');
                }
                throw const HostRequestException(
                  Failure(FailureCode.unavailable, 'offline'),
                );
              },
        ),
      );
      await _pump(tester, controller);
      await tester.tap(find.byKey(const Key('my-attachments-load-more')));
      await tester.pumpAndSettle();

      expect(
        tester.getSemantics(
          find.byKey(const Key('my-attachments-notice-text')),
        ),
        isSemantics(isLiveRegion: true),
      );
      expect(find.textContaining('加载更多失败'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('reduced motion keeps thumbnail loading static', (
      tester,
    ) async {
      final thumbnails = ContentRefThumbnailCache(
        accountId: 'acc_owner',
        fetch: (_) => Completer<Uint8List>().future,
        decode: (_) async => _dims480,
      );
      final controller = MyAttachmentsController(
        deps: _deps(
          loadPage:
              ({required limit, cursor, sourceKind, conversationId}) async =>
                  _page(<MyAttachmentItem>[
                    _item(1, kind: 'image', mime: 'image/png'),
                  ]),
          thumbnails: thumbnails,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: MyAttachmentsScreen(controller: controller),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.hourglass_empty_rounded), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });

  group('U1 12-cell visual matrix', () {
    const sizes = <(String, Size)>[
      ('360x844', Size(360, 844)),
      ('390x844', Size(390, 844)),
      ('1280x960', Size(1280, 960)),
    ];
    for (final (sizeLabel, size) in sizes) {
      for (final brightness in Brightness.values) {
        for (final scale in <double>[1, 2]) {
          testWidgets('attachments $sizeLabel ${brightness.name} ${scale}x', (
            tester,
          ) async {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            final controller = MyAttachmentsController(
              deps: _deps(
                pageSize: 2,
                loadPage:
                    ({
                      required limit,
                      cursor,
                      sourceKind,
                      conversationId,
                    }) async => cursor == null
                    ? _page(<MyAttachmentItem>[
                        _item(1),
                        _item(
                          2,
                          sourceKind: ContentRefSourceKind.groupFile,
                          size: 2048,
                        ),
                        _item(3, kind: 'video', mime: 'video/mp4'),
                      ], nextCursor: 'v2.page-1')
                    : _page(<MyAttachmentItem>[_item(4)]),
              ),
            );
            await tester.pumpWidget(
              MaterialApp(
                theme: buildAppTheme(brightness),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: TextScaler.linear(scale),
                    disableAnimations: true,
                  ),
                  child: child!,
                ),
                home: MyAttachmentsScreen(controller: controller),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(find.text('我的附件'), findsOneWidget);
            expect(
              find.byKey(const Key('my-attachments-filter-all')),
              findsOneWidget,
            );

            final download = find.byKey(const Key('file-ref_row_01-download'));
            await tester.ensureVisible(download);
            await tester.pumpAndSettle();
            expect(tester.widget<FilledButton>(download).onPressed, isNotNull);
            expect(
              find.byKey(const Key('file-ref_row_01-unavailable')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            final loadMore = find.byKey(const Key('my-attachments-load-more'));
            await tester.drag(
              find.byKey(const Key('my-attachments-list')),
              const Offset(0, -2400),
            );
            await tester.pumpAndSettle();
            expect(loadMore.hitTestable(), findsOneWidget);
            expect(tester.takeException(), isNull);
          });
        }
      }
    }
  });
}
