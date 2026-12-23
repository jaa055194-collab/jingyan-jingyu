import 'dart:async';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

typedef _Call = ({
  String method,
  String path,
  Map<String, Object?>? body,
  Map<String, String>? query,
});

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Future<Map<String, Object?>> Function(_Call call)? onRequest;
  final List<_Call> calls = <_Call>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    final call = (
      method: method,
      path: path,
      body: body == null ? null : Map<String, Object?>.from(body),
      query: query == null ? null : Map<String, String>.from(query),
    );
    calls.add(call);
    final handler = onRequest;
    if (handler != null) return handler(call);
    return <String, Object?>{};
  }
}

const String _refA = 'ref_HoaBfTGhkMaL1xBKjUdsiQ7QkJnoTrbc';
const String _refB = 'ref_HUS4v6A_mez7WbL0HI3V8TGMBsb6UfGz';

Map<String, Object?> _item({
  String refId = _refA,
  String sourceKind = 'message',
  String sourceId = 'msg_0123456789abcdef',
  String slot = 'attachment',
  String scopeId = 'conv_a',
  String attachmentId = 'att_0123456789abcdef',
  String kind = 'file',
  String mime = 'application/pdf',
  int size = 12345,
  int revision = 1,
  int contentVersion = 1,
  String createdAt = '2026-12-21T01:00:00.000000Z',
}) => <String, Object?>{
  'refId': refId,
  'sourceKind': sourceKind,
  'sourceId': sourceId,
  'slot': slot,
  'scopeId': scopeId,
  'attachmentId': attachmentId,
  'kind': kind,
  'mime': mime,
  'size': size,
  'revision': revision,
  'contentVersion': contentVersion,
  'createdAt': createdAt,
};

void main() {
  group('MyAttachmentItem.fromJson', () {
    test('parses the full item, including generated-image sourceAiId', () {
      final item = MyAttachmentItem.fromJson(<String, Object?>{
        ..._item(
          sourceKind: 'generated_image',
          sourceId: 'gen_0123456789abcdef',
          scopeId: 'acc_owner',
          attachmentId: 'att_0123456789abcdef',
          kind: 'image',
          mime: 'image/png',
          createdAt: '2026-12-21T01:00:00.123Z',
        ),
        'sourceAiId': 'ai_0123456789abcdef',
      });
      expect(item.refId, _refA);
      expect(item.sourceKind, ContentRefSourceKind.generatedImage);
      expect(item.sourceId, 'gen_0123456789abcdef');
      expect(item.scopeId, 'acc_owner');
      expect(item.kind, 'image');
      expect(item.mime, 'image/png');
      expect(item.size, 12345);
      expect(item.revision, 1);
      expect(item.contentVersion, 1);
      expect(item.createdAt, DateTime.utc(2026, 12, 21, 1, 0, 0, 123));
      expect(item.sourceAiId, 'ai_0123456789abcdef');
    });

    test('accepts every source kind wire value', () {
      for (final kind in ContentRefSourceKind.values) {
        final item = MyAttachmentItem.fromJson(
          _item(sourceKind: kind.wire, slot: 'attachment'),
        );
        expect(item.sourceKind, kind);
      }
    });

    test('rejects extra, missing and malformed fields', () {
      final invalid = <Object?>[
        // extra unknown field
        <String, Object?>{..._item(), 'path': '/secret'},
        // missing field
        <String, Object?>{..._item()}..remove('contentVersion'),
        // sourceAiId on a non-generated source
        <String, Object?>{..._item(), 'sourceAiId': 'ai_0123456789abcdef'},
        // bad refId (too long / bad characters)
        _item(refId: 'ref_${'a' * 80}'),
        _item(refId: 'ref_bad space'),
        // unknown source kind
        _item(sourceKind: 'drive'),
        // invalid kind syntax
        _item(kind: 'File'),
        // empty / oversized / control mime
        _item(mime: ''),
        _item(mime: 'application/${'x' * 300}'),
        _item(mime: 'application/pdf\n'),
        // negative size / zero revisions
        _item(size: -1),
        _item(revision: 0),
        _item(contentVersion: 0),
        <String, Object?>{..._item(), 'size': '12'},
        // timestamps must be UTC ISO with Z
        _item(createdAt: '2026-12-21T01:00:00+08:00'),
        _item(createdAt: '2026-12-21 01:00:00'),
        _item(createdAt: '2026-12-21T01:00:00.000000Z\n'),
        // non-map
        'not-an-object',
      ];
      for (final raw in invalid) {
        expect(
          () => MyAttachmentItem.fromJson(raw),
          throwsA(isA<FormatException>()),
          reason: '$raw',
        );
      }
    });
  });

  group('MyAttachmentsApi.list', () {
    late _FakeConnection connection;
    late MyAttachmentsApi api;

    setUp(() {
      connection = _FakeConnection();
      api = MyAttachmentsApi(connection);
    });

    test('sends only whitelisted query parameters and parses a page', () async {
      connection.onRequest = (call) async => <String, Object?>{
        'items': <Object?>[
          _item(),
          _item(
            refId: _refB,
            sourceKind: 'group_album',
            sourceId: 'ga_0123456789abcdef',
            scopeId: 'conv_b',
            kind: 'image',
            mime: 'image/png',
          ),
        ],
        'nextCursor': 'v2.opaque.cursor',
      };
      final page = await api.list(
        limit: 2,
        sourceKind: ContentRefSourceKind.message,
        conversationId: 'conv_a',
      );
      expect(connection.calls, hasLength(1));
      final call = connection.calls.single;
      expect(call.method, 'GET');
      expect(call.path, '/api/v1/my-attachments');
      expect(call.body, isNull);
      expect(call.query, {
        'limit': '2',
        'sourceKind': 'message',
        'conversationId': 'conv_a',
      });
      expect(page.items, hasLength(2));
      expect(page.items.first.refId, _refA);
      expect(page.items.last.sourceKind, ContentRefSourceKind.groupAlbum);
      expect(page.nextCursor, 'v2.opaque.cursor');
      expect(page.hasMore, isTrue);
    });

    test('omits unset filters, passes cursor verbatim, accepts null cursor', () async {
      connection.onRequest = (call) async => <String, Object?>{
        'items': <Object?>[],
        'nextCursor': null,
      };
      final page = await api.list(cursor: 'v2.abc-DEF_123');
      expect(connection.calls.single.query, {
        'limit': '50',
        'cursor': 'v2.abc-DEF_123',
      });
      expect(page.items, isEmpty);
      expect(page.nextCursor, isNull);
      expect(page.hasMore, isFalse);
    });

    test('rejects locally invalid arguments before any request', () async {
      expect(() => api.list(limit: 0), throwsArgumentError);
      expect(() => api.list(limit: 101), throwsArgumentError);
      expect(() => api.list(cursor: ''), throwsArgumentError);
      expect(
        () => api.list(conversationId: 'bad conv'),
        throwsArgumentError,
      );
      expect(connection.calls, isEmpty);
    });

    test('rejects malformed pages: extra keys, wrong cursor type, too many items', () async {
      final malformed = <Object?>[
        <String, Object?>{'items': <Object?>[], 'nextCursor': null, 'total': 0},
        <String, Object?>{'items': <Object?>[]},
        <String, Object?>{'items': 'nope', 'nextCursor': null},
        <String, Object?>{'items': <Object?>[], 'nextCursor': 12},
        <String, Object?>{'items': <Object?>[], 'nextCursor': ''},
        <String, Object?>{'items': <Object?>[], 'nextCursor': 'x' * 4097},
        <String, Object?>{
          'items': <Object?>[_item(), _item()],
          'nextCursor': null,
        },
      ];
      for (final raw in malformed) {
        connection.onRequest = (call) async => raw! as Map<String, Object?>;
        await expectLater(
          api.list(limit: 1),
          throwsA(isA<FormatException>()),
          reason: '$raw',
        );
      }
    });

    test('maps conflict/forbidden/notFound host failures and keeps codes', () async {
      for (final code in <FailureCode>[
        FailureCode.conflict,
        FailureCode.forbidden,
        FailureCode.notFound,
        FailureCode.unauthenticated,
        FailureCode.invalidArgument,
      ]) {
        connection.onRequest = (call) async =>
            throw HostRequestException(Failure(code, 'host says no'));
        await expectLater(
          api.list(),
          throwsA(
            isA<HostRequestException>().having(
              (HostRequestException e) => e.failure.code,
              'failure.code',
              code,
            ),
          ),
        );
      }
    });

    test('maps socket/http/timeout failures to unavailable', () async {
      for (final error in <Object>[
        const SocketException('down'),
        const HttpException('down'),
        TimeoutException('slow'),
      ]) {
        connection.onRequest = (call) async => throw error;
        await expectLater(
          api.list(),
          throwsA(
            isA<HostRequestException>().having(
              (HostRequestException e) => e.failure.code,
              'failure.code',
              FailureCode.unavailable,
            ),
          ),
        );
      }
    });
  });

  group('hide and revoke', () {
    late _FakeConnection connection;
    late MyAttachmentsApi api;

    setUp(() {
      connection = _FakeConnection();
      api = MyAttachmentsApi(connection);
    });

    test('setHidden sends PUT with exactly {hidden: bool} and checks echo', () async {
      connection.onRequest = (call) async => <String, Object?>{
        'refId': _refA,
        'hidden': true,
      };
      final result = await api.setHidden(_refA, hidden: true);
      expect(result.refId, _refA);
      expect(result.hidden, isTrue);
      final call = connection.calls.single;
      expect(call.method, 'PUT');
      expect(call.path, '/api/v1/content-refs/$_refA/hidden');
      expect(call.body, {'hidden': true});
      expect(call.query, isNull);

      connection.calls.clear();
      connection.onRequest = (call) async => <String, Object?>{
        'refId': _refA,
        'hidden': false,
      };
      final restored = await api.setHidden(_refA, hidden: false);
      expect(restored.hidden, isFalse);
      expect(connection.calls.single.body, {'hidden': false});
    });

    test('setHidden rejects mismatched or malformed echoes and bad ids', () async {
      expect(() => api.setHidden('bad ref', hidden: true), throwsArgumentError);
      final bad = <Object?>[
        <String, Object?>{'refId': _refA, 'hidden': false},
        <String, Object?>{'refId': _refB, 'hidden': true},
        <String, Object?>{'refId': _refA, 'hidden': true, 'revision': 2},
        <String, Object?>{'refId': _refA},
        <String, Object?>{'refId': _refA, 'hidden': 'true'},
      ];
      for (final raw in bad) {
        connection.onRequest = (call) async => raw! as Map<String, Object?>;
        await expectLater(
          api.setHidden(_refA, hidden: true),
          throwsA(isA<FormatException>()),
          reason: '$raw',
        );
      }
    });

    test('revoke sends POST {expectedRevision} and parses revoked/deleted', () async {
      for (final state in <String>['revoked', 'deleted']) {
        connection.calls.clear();
        connection.onRequest = (call) async => <String, Object?>{
          'refId': _refA,
          'sourceKind': 'message',
          'sourceId': 'msg_0123456789abcdef',
          'state': state,
          'revision': 2,
        };
        final result = await api.revoke(_refA, expectedRevision: 1);
        expect(result.refId, _refA);
        expect(result.sourceKind, ContentRefSourceKind.message);
        expect(result.sourceId, 'msg_0123456789abcdef');
        expect(result.state, state);
        expect(result.revision, 2);
        final call = connection.calls.single;
        expect(call.method, 'POST');
        expect(call.path, '/api/v1/content-refs/$_refA/revoke');
        expect(call.body, {'expectedRevision': 1});
        expect(call.query, isNull);
      }
    });

    test('revoke rejects bad local revision and malformed responses', () async {
      expect(() => api.revoke(_refA, expectedRevision: 0), throwsArgumentError);
      expect(() => api.revoke('bad ref', expectedRevision: 1), throwsArgumentError);
      final bad = <Object?>[
        <String, Object?>{
          'refId': _refB,
          'sourceKind': 'message',
          'sourceId': 'msg_1',
          'state': 'revoked',
          'revision': 2,
        },
        <String, Object?>{
          'refId': _refA,
          'sourceKind': 'message',
          'sourceId': 'msg_1',
          'state': 'active',
          'revision': 2,
        },
        <String, Object?>{
          'refId': _refA,
          'sourceKind': 'message',
          'sourceId': 'msg_1',
          'state': 'revoked',
          'revision': 0,
        },
        <String, Object?>{
          'refId': _refA,
          'sourceKind': 'message',
          'sourceId': 'msg_1',
          'state': 'revoked',
          'revision': 2,
          'extra': true,
        },
        <String, Object?>{
          'refId': _refA,
          'sourceKind': 'unknown',
          'sourceId': 'msg_1',
          'state': 'revoked',
          'revision': 2,
        },
      ];
      for (final raw in bad) {
        connection.onRequest = (call) async => raw! as Map<String, Object?>;
        await expectLater(
          api.revoke(_refA, expectedRevision: 1),
          throwsA(isA<FormatException>()),
          reason: '$raw',
        );
      }
    });

    test('revoke surfaces 409 conflict and 404/403 without swallowing them', () async {
      for (final code in <FailureCode>[
        FailureCode.conflict,
        FailureCode.notFound,
        FailureCode.forbidden,
      ]) {
        connection.onRequest = (call) async =>
            throw HostRequestException(Failure(code, 'no'));
        await expectLater(
          api.revoke(_refA, expectedRevision: 1),
          throwsA(
            isA<HostRequestException>().having(
              (HostRequestException e) => e.failure.code,
              'failure.code',
              code,
            ),
          ),
        );
      }
    });
  });
}
