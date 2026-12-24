import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'support/export_package_fixtures.dart';

void main() {
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  late HostConnection connection;
  late LifecycleApi api;
  late ExportPackageFixture fixture;
  late int chunkStatus;
  final requests = <(String, String)>[];
  Object? preflightBody;

  setUp(() async {
    fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'token',
    );
    api = LifecycleApi(connection);
    chunkStatus = 200;
    requests.clear();
    preflightBody = null;
    subscription = server.listen((request) async {
      requests.add((request.method, request.uri.path));
      final body = await utf8.decoder.bind(request).join();
      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/lifecycle/export/preflight') {
        preflightBody = jsonDecode(body);
        request.response.write(jsonEncode(fixture.preflightJson));
      } else if (request.method == 'POST' &&
          request.uri.path == '/api/v1/lifecycle/export/packages') {
        request.response.write(jsonEncode(fixture.packageJson));
      } else if (request.method == 'GET' &&
          request.uri.path ==
              '/api/v1/lifecycle/export/packages/${fixture.packageId}') {
        request.response.write(jsonEncode(fixture.packageJson));
      } else if (request.method == 'GET' &&
          request.uri.path ==
              '/api/v1/lifecycle/export/packages/${fixture.packageId}/file') {
        request.response.statusCode = chunkStatus;
        if (chunkStatus != 200) {
          request.response.write('{"error":"conflict","detail":"secret-xyz"}');
        } else {
          final path = request.uri.queryParameters['path']!;
          final index = int.parse(request.uri.queryParameters['chunk']!);
          final file = fixture.package.file(path)!;
          final offset = index * fixture.package.chunkSizeBytes;
          final end = math.min(offset + fixture.package.chunkSizeBytes, file.size);
          final bytes = Uint8List.fromList(
            fixture.files[path]!.sublist(offset, end),
          );
          request.response.headers.set(
            'content-type',
            file.kind == 'binary'
                ? 'application/octet-stream'
                : 'text/plain; charset=utf-8',
          );
          request.response.headers.set('x-export-package-id', fixture.packageId);
          request.response.headers.set('x-export-path', path);
          request.response.headers.set('x-export-chunk-index', '$index');
          request.response.headers.set('x-export-chunk-count', '${file.chunkCount}');
          request.response.headers.set('x-export-offset', '$offset');
          request.response.headers.set('x-export-chunk-size', '${bytes.length}');
          request.response.headers.set('x-export-file-size', '${file.size}');
          request.response.headers.set('x-export-file-sha256', file.sha256);
          request.response.headers.set(
            'x-export-chunk-sha256',
            sha256.convert(bytes).toString(),
          );
          request.response.add(bytes);
        }
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await subscription.cancel();
    await connection.close();
    await server.close(force: true);
  });

  test('preflight/create/get use the v2 routes and typed models', () async {
    final preflight = await api.preflightV2();
    expect((preflightBody as Map)['packageFormat'], 2);
    expect(preflight.formatVersion, 2);
    expect(preflight.domain('chatHistory')!.counts['conversations'], 1);
    expect(preflight.domain('aiProviders')!.state, 'excluded');
    expect(preflight.unsupportedDomains.map((entry) => entry.id), [
      'accountSettings',
      'deviceLocalModels',
    ]);
    expect(preflight.complete, isFalse);

    final created = await api.createPackage();
    expect(created.packageId, fixture.packageId);
    expect(created.totalBytes, fixture.totalBytes);
    expect(created.counts['messages'], 3);
    expect(created.files, hasLength(fixture.package.files.length));
    expect(created.missingModels.single.label, '旧模型');
    expect(created.partialDomains, ['uploadedModelAssets']);
    expect(created.sha256sums, fixture.package.sha256sums);

    final rechecked = await api.getPackage(fixture.packageId);
    expect(rechecked.packageId, fixture.packageId);
    expect(rechecked.chunkSizeBytes, fixture.package.chunkSizeBytes);

    expect(requests, [
      ('POST', '/api/v1/lifecycle/export/preflight'),
      ('POST', '/api/v1/lifecycle/export/packages'),
      ('GET', '/api/v1/lifecycle/export/packages/${fixture.packageId}'),
    ]);
  });

  test('downloadChunk returns the bounded bytes and metadata', () async {
    const path = 'attachments/att-big';
    final file = fixture.package.file(path)!;
    final chunk = await api.downloadChunk(
      packageId: fixture.packageId,
      path: path,
      chunkIndex: 0,
      maxChunkBytes: fixture.package.chunkSizeBytes,
    );
    expect(chunk.packageId, fixture.packageId);
    expect(chunk.path, path);
    expect(chunk.index, 0);
    expect(chunk.chunkCount, file.chunkCount);
    expect(chunk.offset, 0);
    expect(chunk.fileSize, file.size);
    expect(chunk.fileSha256, file.sha256);
    expect(chunk.bytes, fixture.files[path]!.sublist(0, 16));
    expect(chunk.contentType, 'application/octet-stream');
    expect(chunk.chunkSha256, isNotEmpty);
    expect(requests.single, (
      'GET',
      '/api/v1/lifecycle/export/packages/${fixture.packageId}/file',
    ));
  });

  test('chunk 409 and 404 keep their failure classification', () async {
    final file = fixture.package.file('persona.json')!;
    chunkStatus = 409;
    await expectLater(
      api.downloadChunk(
        packageId: fixture.packageId,
        path: 'persona.json',
        chunkIndex: 0,
        maxChunkBytes: file.size,
      ),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.conflict,
        ),
      ),
    );
    chunkStatus = 404;
    await expectLater(
      api.downloadChunk(
        packageId: fixture.packageId,
        path: 'persona.json',
        chunkIndex: 0,
        maxChunkBytes: file.size,
      ),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.notFound,
        ),
      ),
    );
  });
}
