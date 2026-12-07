import 'dart:async';
import 'dart:typed_data';

import 'package:client_flutter/features/companion/diary_screen.dart';

import 'dart:io';

import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// 真实 PNG 字节（48×32，程序生成），不是 mockup。
final _pngBytes = File('test/fixtures/ac12_producers_illustration.png')
    .readAsBytesSync();

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> Function(String path)? getter;
  Map<String, Object?> Function(String method, String path)? writer;
  final List<(String, String)> requests = [];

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
    if (method == 'GET') {
      final json = getter?.call(path);
      if (json == null) throw StateError('unexpected GET $path');
      return json;
    }
    final json = writer?.call(method, path);
    if (json == null) throw StateError('unexpected $method $path');
    return json;
  }
}

Map<String, Object?> _diaryJson({required bool visible}) => {
  'id': 'diary-1',
  'day': '2026-12-07',
  'status': 'written',
  'written': true,
  'visible': visible,
  'content': visible ? '今天的日记' : null,
  'skippedReason': null,
  'shareOfferId': null,
  'sharePending': false,
  'attachmentId': 'attachment-1',
  'generationId': 'generation-1',
  'generated': true,
  'generatedLabel': '生成',
  'createdAt': '2026-12-07T15:00:00.000Z',
};

Map<String, Object?> _imageApprovalJson() => {
  'itemId': 'image_approval:approval-1',
  'type': 'image_approval',
  'title': '她想给今天的日记配一张图',
  'aiAccountId': 'ai-1',
  'detail': null,
  'expiresAt': '2026-12-14T15:00:00.000Z',
  'createdAt': '2026-12-07T15:00:00.000Z',
  'metadata': {
    'generationId': 'generation-1',
    'scene': 'diary_illustration',
    'targetKind': 'diary',
    'targetId': 'diary-1',
    'attachmentId': 'attachment-1',
  },
};

void main() {
  testWidgets('moment reserves its image box while bytes load', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final gate = Completer<Uint8List>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MomentsScreen(
            loadFeed: ({afterSeq, limit = 20, topic}) async => MomentFeed(
              moments: List<Moment>.unmodifiable([
                Moment(
                  id: 'moment-1',
                  authorId: 'ai-1',
                  authorName: '小鲸',
                  visibility: MomentVisibility.friends,
                  text: '今天的晚霞很好看',
                  topics: const ['插画'],
                  seq: 1,
                  createdAt: DateTime.utc(2026, 12, 7, 14),
                  likeCount: 0,
                  commentCount: 0,
                  likedByMe: false,
                  attachmentId: 'attachment-1',
                  generated: true,
                  generatedLabel: '生成',
                ),
              ]),
              hasMore: false,
              nextAfterSeq: null,
            ),
            loadAttachment: (_) => gate.future,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const Key('moments-image-loading-moment-1')),
      findsOneWidget,
    );
    final before = tester.getRect(
      find.byKey(const Key('moments-image-box-moment-1')),
    );
    gate.complete(_pngBytes);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-image-moment-1')), findsOneWidget);
    expect(find.text('生成'), findsOneWidget);
    expect(find.textContaining('非真实照片'), findsOneWidget);
    final after = tester.getRect(
      find.byKey(const Key('moments-image-box-moment-1')),
    );
    expect(after.size, before.size);
  });

  testWidgets('moment image errors are honest and contain no host detail', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MomentsScreen(
            loadFeed: ({afterSeq, limit = 20, topic}) async => MomentFeed(
              moments: List<Moment>.unmodifiable([
                Moment(
                  id: 'moment-1',
                  authorId: 'ai-1',
                  authorName: '小鲸',
                  visibility: MomentVisibility.friends,
                  text: '今天的晚霞很好看',
                  topics: const [],
                  seq: 1,
                  createdAt: DateTime.utc(2026, 12, 7, 14),
                  likeCount: 0,
                  commentCount: 0,
                  likedByMe: false,
                  attachmentId: 'attachment-1',
                  generated: true,
                  generatedLabel: '生成',
                ),
              ]),
              hasMore: false,
              nextAfterSeq: null,
            ),
            loadAttachment: (_) async => throw const HostRequestException(
              Failure(FailureCode.unavailable, 'private-host-detail'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('生成图片读取失败'), findsOneWidget);
    expect(find.textContaining('private-host-detail'), findsNothing);
  });

  testWidgets('visible diary shows its generated illustration and provenance', (
    tester,
  ) async {
    final connection = _FixtureConnection();
    final api = CompanionApi(connection);
    connection.getter = (_) => {
      'items': [_diaryJson(visible: true)],
    };
    final bytes = _pngBytes;
    await tester.pumpWidget(
      MaterialApp(
        home: DiaryScreen(
          api: api,
          aiAccountId: 'ai-1',
          loadIllustration: (_) async => bytes,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('diary-illustration-2026-12-07')),
      findsOneWidget,
    );
    expect(find.text('生成'), findsOneWidget);
    expect(find.textContaining('不是真实照片'), findsOneWidget);
  });

  testWidgets('private diary does not load its illustration', (tester) async {
    final connection = _FixtureConnection();
    final api = CompanionApi(connection);
    connection.getter = (_) => {
      'items': [_diaryJson(visible: false)],
    };
    var loads = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DiaryScreen(
          api: api,
          aiAccountId: 'ai-1',
          loadIllustration: (_) async {
            loads++;
            return _pngBytes;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 0);
    expect(
      find.byKey(const Key('diary-illustration-2026-12-07')),
      findsNothing,
    );
  });

  testWidgets('image approval renders its preview and reuses decide API', (
    tester,
  ) async {
    final connection = _FixtureConnection();
    final api = CompanionApi(connection);
    connection.getter = (_) => {
      'items': [_imageApprovalJson()],
      'counts': {'image_approval': 1},
    };
    connection.writer = (method, path) => {'status': 'approved'};
    final bytes = _pngBytes;
    final previews = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: ProposalInboxScreen(
          api: api,
          aiAccountId: 'ai-1',
          loadImage: (generationId) async {
            previews.add(generationId);
            return bytes;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('生图审批'), findsOneWidget);
    expect(
      find.byKey(const Key('inbox-image-preview-image_approval:approval-1')),
      findsOneWidget,
    );
    expect(previews, ['generation-1']);
    await tester.tap(
      find.byKey(const Key('inbox-approve-image_approval:approval-1')),
    );
    await tester.pumpAndSettle();
    expect(
      connection.requests,
      contains((
        'POST',
        '/api/v1/ai-profiles/ai-1/proposal-inbox/image_approval%3Aapproval-1',
      )),
    );
  });
}
