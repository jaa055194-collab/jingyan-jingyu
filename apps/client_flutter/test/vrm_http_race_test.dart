import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:client_flutter/features/world/public_vrm_api.dart';
import 'package:client_flutter/features/world/public_vrm_service.dart';

void main() {
  test(
    'loopback SQLite: abort first and committed receipt after cancellation',
    () async {
      final host = await Process.start(
        'dart',
        ['run', 'test/vrm_http_fixture.dart'],
        workingDirectory: '../host',
        runInShell: Platform.isWindows,
      );
      host.stderr.transform(utf8.decoder).listen(stderr.writeln);
      final lines = StreamIterator(
        host.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      addTearDown(() async {
        host.stdin.writeln('stop');
        await host.stdin.close();
        await host.exitCode.timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            host.kill();
            return -1;
          },
        );
        await lines.cancel();
      });
      int? port;
      while (port == null && await lines.moveNext()) {
        port = int.tryParse(lines.current);
      }
      expect(port, isNotNull);
      final origin = Uri.parse('http://127.0.0.1:$port');
      final direct = WorldPublicVrmApi(
        WorldApi(HostConnection(origin, 'test')),
      );
      final data = Uint8List.fromList([1, 2, 3]);
      final digest = vrmSha256Hex(data);
      await direct.createAsset(assetId: 'cancelled');
      await direct.uploadChunk(assetId: 'cancelled', index: 0, bytes: data);
      await direct.abortAsset('cancelled');
      await direct.abortAsset('cancelled');
      await expectLater(
        direct.completeAsset(
          assetId: 'cancelled',
          sha256: digest,
          sizeBytes: 3,
        ),
        throwsA(anything),
      );
      expect(await direct.ownAssets(), isEmpty);
      host.stdin.writeln('usage');
      expect(await lines.moveNext(), isTrue);
      expect(jsonDecode(lines.current), [0, 0]);
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient();
      final committed = Completer<void>();
      final release = Completer<void>();
      final temp = await Directory.systemTemp.createTemp('vrm-client-');
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        client.close(force: true);
        await proxy.close(force: true);
        await temp.delete(recursive: true);
      });
      proxy.listen((request) async {
        final upstream = await client.openUrl(
          request.method,
          origin.resolveUri(request.uri),
        );
        upstream.headers.set(
          'authorization',
          request.headers.value('authorization')!,
        );
        upstream.headers.contentType = ContentType.json;
        await upstream.addStream(request);
        final response = await upstream.close();
        final body = await response.fold<List<int>>(
          [],
          (out, chunk) => out..addAll(chunk),
        );
        if (request.uri.path.endsWith('/complete') && !committed.isCompleted) {
          committed.complete();
          await release.future;
        }
        request.response.statusCode = response.statusCode;
        request.response.headers.contentType = ContentType.json;
        request.response.add(body);
        await request.response.close();
      });
      final api = WorldPublicVrmApi(
        WorldApi(
          HostConnection(Uri.parse('http://127.0.0.1:${proxy.port}'), 'test'),
        ),
      );
      final service = PublicVrmService(
        accountId: 'owner_a',
        api: api,
        cacheDir: temp,
      );
      final token = VrmUploadCancellation();
      final upload = service.upload(
        bytes: data,
        assetId: 'saved',
        cancellation: token,
      );
      await committed.future.timeout(const Duration(seconds: 10));
      token.cancel();
      await direct.abortAsset('saved');
      expect((await direct.ownAssets()).single.sha256, digest);
      release.complete();
      expect((await upload).sha256, digest);
      expect(
        (await direct.completeAsset(
          assetId: 'saved',
          sha256: digest,
          sizeBytes: 3,
        )).sha256,
        digest,
      );
      host.stdin.writeln('usage');
      expect(await lines.moveNext(), isTrue);
      expect(jsonDecode(lines.current), [1, 3]);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
