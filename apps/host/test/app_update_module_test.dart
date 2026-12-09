import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _token = 'app-update-test-token';

final class _FakeReleaseStore implements AppReleaseStore {
  _FakeReleaseStore(this.release);

  AppRelease? release;
  final Map<String, AppRelease> byName = {};

  @override
  Future<AppRelease?> latest() async => release;

  @override
  Future<AppRelease?> byFileName(String fileName) async => byName[fileName];
}

Future<Principal?> _authenticate(HostRequest request) async {
  final header = request.headers['authorization'];
  if (header != 'Bearer $_token') return null;
  return const Principal(accountId: 'account-1', deviceId: 'device-1');
}

({Router router, Pipeline pipeline}) _pipeline(AppReleaseStore store) {
  final router = Router();
  AppUpdateModule(store: store).mount(router);
  return (
    router: router,
    pipeline: Pipeline(router: router, authenticate: _authenticate),
  );
}

String _downloadPath(String fileName) => Routes.appUpdateDownload.replaceAll(
  '{fileName}',
  Uri.encodeComponent(fileName),
);

void main() {
  late Directory temp;
  late File apk;
  late List<int> bytes;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('jingyu-app-update-');
    bytes = List<int>.generate(4096, (index) => (index * 17 + 3) % 251);
    apk = File('${temp.path}/jingyu-1.0.2+3.apk');
    await apk.writeAsBytes(bytes, flush: true);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  AppRelease release() => AppRelease(
    fileName: 'jingyu-1.0.2+3.apk',
    versionName: '1.0.2',
    versionCode: 3,
    sizeBytes: bytes.length,
    sha256: 'a' * 64,
    publishedAt: DateTime.utc(2026, 12, 9, 10),
    path: apk.path,
  );

  group('manifest route', () {
    test('requires login', () async {
      final store = _FakeReleaseStore(release());
      final response = await _pipeline(store).pipeline.handle(
        HostRequest(method: 'GET', path: Routes.appUpdate),
      );
      expect(response.status, 401);
      expect(store.release, isNotNull, reason: 'unauthenticated never reaches the store');
    });

    test('reports available:false when nothing is published', () async {
      final response = await _pipeline(_FakeReleaseStore(null)).pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.appUpdate,
          headers: {'authorization': 'Bearer $_token'},
        ),
      );
      expect(response.status, 200);
      expect(response.headers['cache-control'], 'no-store');
      expect(jsonDecode(response.encodeBody()), {'available': false});
    });

    test('reports the published release with a download path', () async {
      final published = release();
      final response = await _pipeline(_FakeReleaseStore(published)).pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.appUpdate,
          headers: {'authorization': 'Bearer $_token'},
        ),
      );
      expect(response.status, 200);
      final body = jsonDecode(response.encodeBody()) as Map<String, Object?>;
      expect(body.keys.toSet(), {
        'available',
        'fileName',
        'versionName',
        'versionCode',
        'sizeBytes',
        'sha256',
        'publishedAt',
        'downloadPath',
      });
      expect(body['available'], true);
      expect(body['fileName'], 'jingyu-1.0.2+3.apk');
      expect(body['versionName'], '1.0.2');
      expect(body['versionCode'], 3);
      expect(body['sizeBytes'], bytes.length);
      expect(body['sha256'], 'a' * 64);
      expect(body['publishedAt'], '2026-12-09T10:00:00.000Z');
      expect(body['downloadPath'], _downloadPath('jingyu-1.0.2+3.apk'));
    });

    test('rejects extra query parameters', () async {
      final response = await _pipeline(_FakeReleaseStore(release())).pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.appUpdate,
          headers: {'authorization': 'Bearer $_token'},
          query: const {'debug': '1'},
        ),
      );
      expect(response.status, 400);
    });
  });

  group('download route', () {
    test('requires login and never leaks the host path to the client', () async {
      final store = _FakeReleaseStore(null);
      store.byName['jingyu-1.0.2+3.apk'] = release();
      final unauthenticated = await _pipeline(store).pipeline.handle(
        HostRequest(method: 'GET', path: _downloadPath('jingyu-1.0.2+3.apk')),
      );
      expect(unauthenticated.status, 401);
      expect(unauthenticated.headers[appReleaseFileHeader], isNull);

      final authorized = await _pipeline(store).pipeline.handle(
        HostRequest(
          method: 'GET',
          path: _downloadPath('jingyu-1.0.2+3.apk'),
          headers: {'authorization': 'Bearer $_token'},
        ),
      );
      expect(authorized.status, 200);
      expect(authorized.headers[appReleaseFileHeader], apk.path);
      expect(authorized.headers[appReleaseFileNameHeader], 'jingyu-1.0.2+3.apk');
      expect(authorized.headers['content-type'], appReleaseMimeType);
    });

    test('unknown release is a 404 with an error code only', () async {
      final response = await _pipeline(_FakeReleaseStore(null)).pipeline.handle(
        HostRequest(
          method: 'GET',
          path: _downloadPath('jingyu-9.9.9+99.apk'),
          headers: {'authorization': 'Bearer $_token'},
        ),
      );
      expect(response.status, 404);
      expect(response.encodeBody(), '{"error":"not_found"}');
    });
  });

  group('over a real HTTP server', () {
    late HttpServer server;
    late Future<void> serving;
    late HttpClient client;
    late DirectoryAppReleaseStore store;

    setUp(() async {
      store = DirectoryAppReleaseStore(temp.path);
      final built = _pipeline(store);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      serving = serve(server, built.pipeline);
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await server.close(force: true);
      await serving;
    });

    Future<HttpClientResponse> get(String path, {String? token}) async {
      final request = await client.get('127.0.0.1', server.port, path);
      if (token != null) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      return request.close();
    }

    test('manifest then download returns exactly the APK bytes', () async {
      final manifestResponse = await get(Routes.appUpdate, token: _token);
      expect(manifestResponse.statusCode, 200);
      final manifest =
          jsonDecode(await utf8.decoder.bind(manifestResponse).join())
              as Map<String, Object?>;
      expect(manifest['available'], true);
      expect(manifest['fileName'], 'jingyu-1.0.2+3.apk');

      final download = await get(manifest['downloadPath']! as String, token: _token);
      expect(download.statusCode, 200);
      expect(
        download.headers.contentType?.mimeType,
        appReleaseMimeType,
      );
      expect(download.headers.contentLength, bytes.length);
      expect(download.headers.value('x-jingyu-response-file'), isNull);
      expect(
        download.headers.value('content-disposition'),
        'attachment; filename="jingyu-1.0.2+3.apk"',
      );
      final body = await download.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      expect(body, bytes);
    });

    test('manifest and download reject anonymous requests', () async {
      final manifest = await get(Routes.appUpdate);
      expect(manifest.statusCode, 401);
      await manifest.drain<void>();
      final download = await get(_downloadPath('jingyu-1.0.2+3.apk'));
      expect(download.statusCode, 401);
      await download.drain<void>();
    });

    test('missing file on disk returns 404 instead of a broken body', () async {
      final manifest = await get(Routes.appUpdate, token: _token);
      await manifest.drain<void>();
      await apk.delete();
      final download = await get(_downloadPath('jingyu-1.0.2+3.apk'), token: _token);
      expect(download.statusCode, 404);
      expect(await utf8.decoder.bind(download).join(), '{"error":"not_found"}');
    });
  });
}
