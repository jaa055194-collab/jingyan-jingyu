import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/content_download_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

final class _Scenario {
  Uint8List bytes = Uint8List.fromList(utf8.encode('hello download world'));
  int metadataStatus = 200;
  int chunkStatus = 200;
  String metadataContentType = 'application/json';
  String metadataCacheControl = 'no-store';
  String contentType = 'application/octet-stream';
  String contentDisposition = 'attachment';
  String cacheControl = 'no-store';
  String contentTypeOptions = 'nosniff';
  bool omitVersionHeader = false;
  bool wrongVersionHeader = false;
  bool wrongChunkDigest = false;
  bool holdChunk = false;
  bool holdMetadata = false;
  Completer<void> chunkStarted = Completer<void>();
  Completer<void> releaseChunk = Completer<void>();
  Completer<void> metadataStarted = Completer<void>();
  Completer<void> releaseMetadata = Completer<void>();

  Map<String, Object?> metadata({int? version, int? size}) => {
    'refId': 'ref_test',
    'version': version ?? 1,
    'mime': 'application/octet-stream',
    'size': size ?? bytes.length,
    'sha256': _hex(bytes),
    'chunkBytes': 8,
    'downloadOnly': false,
  };
}

void main() {
  late HttpServer server;
  late _Scenario scenario;
  late HostConnection connection;
  late ContentDownloadApi api;

  setUp(() async {
    scenario = _Scenario();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      if (request.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer token') {
        response.statusCode = 401;
        response.write('{"error":"unauthenticated"}');
        await response.close();
        return;
      }
      if (request.uri.path == '/api/v1/content-refs/ref_test') {
        if (scenario.holdMetadata) {
          if (!scenario.metadataStarted.isCompleted) {
            scenario.metadataStarted.complete();
          }
          await scenario.releaseMetadata.future;
        }
        response.statusCode = scenario.metadataStatus;
        response.headers.set('content-type', scenario.metadataContentType);
        response.headers.set('cache-control', scenario.metadataCacheControl);
        response.headers.set('x-content-type-options', 'nosniff');
        response.write(
          jsonEncode(
            scenario.metadataStatus == 200
                ? scenario.metadata()
                : {
                    'error': scenario.metadataStatus == 409
                        ? 'conflict'
                        : 'not_found',
                  },
          ),
        );
        await response.close();
        return;
      }
      if (request.uri.path == '/api/v1/content-refs/ref_test/content') {
        if (scenario.holdChunk) {
          if (!scenario.chunkStarted.isCompleted) {
            scenario.chunkStarted.complete();
          }
          await scenario.releaseChunk.future;
        }
        final offset = int.parse(request.uri.queryParameters['offset']!);
        final length = int.parse(request.uri.queryParameters['length']!);
        final version = int.parse(request.uri.queryParameters['version']!);
        final slice = Uint8List.sublistView(
          scenario.bytes,
          offset,
          offset + length,
        );
        response.statusCode = scenario.chunkStatus;
        if (scenario.chunkStatus != 200) {
          response.write(
            jsonEncode({
              'error': scenario.chunkStatus == 409 ? 'conflict' : 'not_found',
            }),
          );
          await response.close();
          return;
        }
        final chunkDigest = _hex(slice);
        response.headers.set('content-type', scenario.contentType);
        response.headers.set(
          'content-disposition',
          scenario.contentDisposition,
        );
        response.headers.set('cache-control', scenario.cacheControl);
        response.headers.set(
          'x-content-type-options',
          scenario.contentTypeOptions,
        );
        if (!scenario.omitVersionHeader) {
          response.headers.set(
            'x-content-version',
            '${scenario.wrongVersionHeader ? version + 1 : version}',
          );
        }
        response.headers.set('x-content-sha256', _hex(scenario.bytes));
        response.headers.set(
          'x-content-chunk-sha256',
          scenario.wrongChunkDigest ? '0' * 64 : chunkDigest,
        );
        response.headers.set('x-content-offset', '$offset');
        response.headers.set('x-content-length', '$length');
        response.headers.set('x-content-size', '${scenario.bytes.length}');
        response.add(slice);
        await response.close();
        return;
      }
      response.statusCode = 404;
      await response.close();
    });
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'token',
    );
    api = ContentDownloadApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test(
    'reads validated metadata and a header-checked chunk over HTTP',
    () async {
      final metadata = await api.readMetadata('ref_test');
      expect(metadata.refId, 'ref_test');
      expect(metadata.version, 1);
      expect(metadata.size, scenario.bytes.length);
      expect(metadata.chunkBytes, 8);
      final chunk = await api.readChunk(
        refId: 'ref_test',
        metadata: metadata,
        offset: 0,
        length: 8,
      );
      expect(chunk.bytes, scenario.bytes.sublist(0, 8));
      expect(chunk.chunkSha256, _hex(scenario.bytes.sublist(0, 8)));
      final tail = await api.readChunk(
        refId: 'ref_test',
        metadata: metadata,
        offset: 8,
        length: scenario.bytes.length - 8,
      );
      expect(tail.bytes, scenario.bytes.sublist(8));
    },
  );

  test(
    'rejects inline-origin headers, missing no-store and version changes',
    () async {
      final metadata = await api.readMetadata('ref_test');
      scenario.contentType = 'text/html';
      await expectLater(
        api.readChunk(
          refId: 'ref_test',
          metadata: metadata,
          offset: 0,
          length: 8,
        ),
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.invalid,
          ),
        ),
      );
      scenario.contentType = 'application/octet-stream';
      scenario.cacheControl = 'public, no-storex';
      await expectLater(
        api.readChunk(
          refId: 'ref_test',
          metadata: metadata,
          offset: 0,
          length: 8,
        ),
        throwsA(isA<ContentDownloadException>()),
      );
      scenario.cacheControl = 'no-store';
      scenario.contentDisposition = 'attachment-evil';
      await expectLater(
        api.readChunk(
          refId: 'ref_test',
          metadata: metadata,
          offset: 0,
          length: 8,
        ),
        throwsA(isA<ContentDownloadException>()),
      );
      scenario.contentDisposition = 'attachment';
      scenario.metadataCacheControl = 'public';
      await expectLater(
        api.readMetadata('ref_test'),
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.invalid,
          ),
        ),
      );
      scenario.metadataCacheControl = 'no-store';
      scenario.metadataContentType = 'text/html';
      await expectLater(
        api.readMetadata('ref_test'),
        throwsA(isA<ContentDownloadException>()),
      );
      scenario.metadataContentType = 'application/json';
      scenario.wrongVersionHeader = true;
      await expectLater(
        api.readChunk(
          refId: 'ref_test',
          metadata: metadata,
          offset: 0,
          length: 8,
        ),
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.versionChanged,
          ),
        ),
      );
      scenario.wrongVersionHeader = false;
      scenario.omitVersionHeader = true;
      await expectLater(
        api.readChunk(
          refId: 'ref_test',
          metadata: metadata,
          offset: 0,
          length: 8,
        ),
        throwsA(isA<ContentDownloadException>()),
      );
    },
  );

  test('maps revocation/conflict statuses and chunk digest errors', () async {
    final metadata = await api.readMetadata('ref_test');
    scenario.chunkStatus = 404;
    await expectLater(
      api.readChunk(
        refId: 'ref_test',
        metadata: metadata,
        offset: 0,
        length: 8,
      ),
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.revoked,
        ),
      ),
    );
    scenario.chunkStatus = 409;
    await expectLater(
      api.readChunk(
        refId: 'ref_test',
        metadata: metadata,
        offset: 0,
        length: 8,
      ),
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.versionChanged,
        ),
      ),
    );
    scenario.chunkStatus = 200;
    scenario.wrongChunkDigest = true;
    await expectLater(
      api.readChunk(
        refId: 'ref_test',
        metadata: metadata,
        offset: 0,
        length: 8,
      ),
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.digestMismatch,
        ),
      ),
    );
    scenario.metadataStatus = 404;
    await expectLater(
      api.readMetadata('ref_test'),
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.revoked,
        ),
      ),
    );
  });

  test('metadata parser rejects identity mismatches and leaves the size cap to the downloader', () {
    final tooBig = scenario.metadata(size: ContentDownloadLimits.maxBytes + 1);
    final parsed = ContentDownloadMetadata.fromJson(
      tooBig,
      expectedRefId: 'ref_test',
    );
    expect(parsed.size, ContentDownloadLimits.maxBytes + 1);
    expect(
      () => ContentDownloadMetadata.fromJson({
        ...scenario.metadata(),
        'refId': 'ref_other',
      }, expectedRefId: 'ref_test'),
      throwsFormatException,
    );
    expect(
      () => ContentDownloadMetadata.fromJson({
        ...scenario.metadata(),
        'sha256': 'not-a-digest',
      }, expectedRefId: 'ref_test'),
      throwsFormatException,
    );
    expect(
      () => ContentDownloadMetadata.fromJson({
        ...scenario.metadata(),
        'version': 0,
      }, expectedRefId: 'ref_test'),
      throwsFormatException,
    );
  });

  test('cancelling a stalled chunk aborts the HTTP body read', () async {
    final metadata = await api.readMetadata('ref_test');
    scenario.holdChunk = true;
    final stop = HostReadCancellation();
    final future = api.readChunk(
      refId: 'ref_test',
      metadata: metadata,
      offset: 0,
      length: 8,
      cancellation: stop,
    );
    await scenario.chunkStarted.future;
    stop.cancel();
    await expectLater(future, throwsA(isA<Object>()));
    scenario.releaseChunk.complete();
  });

  test(
    'cancelling a stalled metadata read aborts it before any body is parsed',
    () async {
      scenario.holdMetadata = true;
      final stop = HostReadCancellation();
      final future = api.readMetadata('ref_test', cancellation: stop);
      await scenario.metadataStarted.future;
      stop.cancel();
      await expectLater(future, throwsA(isA<Object>()));
      scenario.releaseMetadata.complete();
    },
  );
}
