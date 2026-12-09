import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/app_update_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late AppUpdateApi api;
  late Directory directory;
  late List<int> apkBytes;
  late String apkName;
  late Map<String, Object?> manifest;
  late List<String> requestedPaths;
  late List<String?> authorizations;
  int downloadStatus = 200;
  bool slowDownload = false;
  int? declaredLength;
  int? servedBytes;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'update-token',
    );
    api = AppUpdateApi(connection);
    directory = await Directory.systemTemp.createTemp('jingyu-update-client-');
    apkBytes = List<int>.generate(4096, (index) => (index * 13 + 5) % 251);
    apkName = 'jingyu-1.0.2+3.apk';
    manifest = {
      'available': true,
      'fileName': apkName,
      'versionName': '1.0.2',
      'versionCode': 3,
      'sizeBytes': apkBytes.length,
      'sha256': sha256.convert(apkBytes).toString(),
      'publishedAt': '2026-12-09T10:00:00.000Z',
      'downloadPath': Routes.appUpdateDownload.replaceAll(
        '{fileName}',
        Uri.encodeComponent(apkName),
      ),
    };
    requestedPaths = [];
    authorizations = [];
    downloadStatus = 200;
    slowDownload = false;
    declaredLength = null;
    servedBytes = null;
    server.listen((request) async {
      requestedPaths.add(request.uri.path);
      authorizations.add(request.headers.value(HttpHeaders.authorizationHeader));
      if (request.uri.path == Routes.appUpdate) {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(manifest));
        await request.response.close();
        return;
      }
      request.response.statusCode = downloadStatus;
      if (downloadStatus != 200) {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"error":"not_found"}');
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType.parse(
        'application/vnd.android.package-archive',
      );
      final total = servedBytes ?? apkBytes.length;
      final body = total <= apkBytes.length
          ? apkBytes.sublist(0, total)
          : [...apkBytes, ...List<int>.filled(total - apkBytes.length, 0)];
      // -1 表示不声明长度（分块传输），用于测试"正文不完整"。
      if (declaredLength != -1) {
        request.response.headers.contentLength = declaredLength ?? body.length;
      }
      if (slowDownload) {
        // 关闭缓冲，客户端才会按块收到正文，取消才有可观察的中间状态。
        request.response.bufferOutput = false;
        const chunk = 1024;
        for (var offset = 0; offset < body.length; offset += chunk) {
          final end = (offset + chunk).clamp(0, body.length);
          request.response.add(body.sublist(offset, end));
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      } else {
        request.response.add(body);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  group('manifest', () {
    test('parses a published release and sends the bearer token', () async {
      final release = await api.latest();
      expect(release, isNotNull);
      expect(release!.fileName, apkName);
      expect(release.versionName, '1.0.2');
      expect(release.versionCode, 3);
      expect(release.sizeBytes, apkBytes.length);
      expect(release.sha256, sha256.convert(apkBytes).toString());
      expect(release.publishedAt, DateTime.utc(2026, 12, 9, 10));
      expect(release.downloadPath, manifest['downloadPath']);
      expect(requestedPaths, [Routes.appUpdate]);
      expect(authorizations, ['Bearer update-token']);
    });

    test('available:false means nothing is published', () async {
      manifest = {'available': false};
      expect(await api.latest(), isNull);
    });

    test('rejects malformed manifests instead of guessing', () async {
      final bad = <Map<String, Object?>>[
        {},
        {'available': 'yes'},
        {...manifest, 'fileName': '../evil.apk'},
        {...manifest, 'fileName': 'sub/evil.apk'},
        {...manifest, 'versionCode': 0},
        {...manifest, 'versionCode': '3'},
        {...manifest, 'sizeBytes': 0},
        {...manifest, 'sha256': 'zz'},
        {...manifest, 'publishedAt': 'not-a-date'},
        {...manifest, 'downloadPath': 'https://evil.example/x.apk'},
        {...manifest, 'downloadPath': '/api/v1/app/update/download/../../x'},
        // 下载路径与声明的文件名不一致：拒绝，避免被引向另一个安装包。
        {...manifest, 'downloadPath': '/api/v1/app/update/download/jingyu-9.9.9%2B99.apk'},
      ];
      for (final body in bad) {
        manifest = body;
        await expectLater(api.latest(), throwsFormatException, reason: '$body');
      }
    });
  });

  group('download', () {
    Future<AppUpdateRelease> release() async => (await api.latest())!;

    test('writes only a size- and hash-verified file, with progress', () async {
      final progress = <int>[];
      final file = await api.download(
        await release(),
        directory,
        onProgress: (received, total) {
          expect(total, apkBytes.length);
          progress.add(received);
        },
        isCancelled: () => false,
      );
      expect(file.path, '${directory.path}/$apkName');
      expect(await file.readAsBytes(), apkBytes);
      expect(progress.last, apkBytes.length);
      expect(progress, orderedEquals(progress.toList()..sort()));
      expect(await File('${file.path}.part').exists(), isFalse);
      expect(requestedPaths.last, manifest['downloadPath']);
      expect(authorizations.last, 'Bearer update-token');
    });

    test('hash mismatch never leaves an installable file', () async {
      manifest = {...manifest, 'sha256': 'b' * 64};
      await expectLater(
        api.download(
          await release(),
          directory,
          onProgress: (_, _) {},
          isCancelled: () => false,
        ),
        throwsFormatException,
      );
      expect(await File('${directory.path}/$apkName').exists(), isFalse);
      expect(await File('${directory.path}/$apkName.part').exists(), isFalse);
    });

    test('declared size mismatch is rejected before writing', () async {
      declaredLength = apkBytes.length + 1;
      servedBytes = apkBytes.length + 1;
      await expectLater(
        api.download(
          await release(),
          directory,
          onProgress: (_, _) {},
          isCancelled: () => false,
        ),
        throwsFormatException,
      );
      expect(await File('${directory.path}/$apkName').exists(), isFalse);
    });

    test('truncated body is rejected', () async {
      declaredLength = -1;
      servedBytes = apkBytes.length - 10;
      await expectLater(
        api.download(
          await release(),
          directory,
          onProgress: (_, _) {},
          isCancelled: () => false,
        ),
        throwsFormatException,
      );
      expect(await File('${directory.path}/$apkName').exists(), isFalse);
    });

    test('cancellation stops the download and removes the partial file', () async {
      slowDownload = true;
      var calls = 0;
      await expectLater(
        api.download(
          await release(),
          directory,
          onProgress: (_, _) => calls++,
          isCancelled: () => calls > 0,
        ),
        throwsA(isA<AppUpdateCancelled>()),
      );
      expect(await File('${directory.path}/$apkName').exists(), isFalse);
      expect(await File('${directory.path}/$apkName.part').exists(), isFalse);
    });

    test('401 from the host is reported as unauthenticated', () async {
      downloadStatus = 401;
      await expectLater(
        api.download(
          await release(),
          directory,
          onProgress: (_, _) {},
          isCancelled: () => false,
        ),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unauthenticated,
          ),
        ),
      );
    });
  });
}
