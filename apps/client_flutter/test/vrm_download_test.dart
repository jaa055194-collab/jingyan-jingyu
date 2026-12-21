import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/features/world/public_vrm_api.dart';
import 'package:client_flutter/features/world/public_vrm_service.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

/// P2-11 acceptance: friend VRM downloads travel as bounded binary chunks over a
/// throttled local HTTP server and are verified, cached, cancelled and cleaned
/// up without ever buffering the whole model. The old single Base64 JSON body
/// is only used for small models on hosts without the chunk route.
void main() {
  const blockSize = 524288;
  final block = Uint8List.fromList(List<int>.generate(blockSize, (i) => (i * 7 + 3) & 0xff));
  final blockDigest = sha256.convert(block).toString();

  late HttpServer server;
  late HostConnection connection;
  late Directory cacheDir;
  late PublicVrmService service;
  final paths = <String>[];
  var mode = '';
  var count = 0;
  var overallSha = '';
  var chunkDelay = const Duration(milliseconds: 2);

  Future<PublicVrmRef> reference(int chunks) async {
    count = chunks;
    final digest = await sha256.bind(Stream<List<int>>.fromIterable(Iterable<List<int>>.generate(chunks, (_) => block))).first;
    overallSha = digest.toString();
    return PublicVrmRef(ownerId: 'friend', assetId: 'asset', sha256: overallSha, sizeBytes: chunks * blockSize);
  }

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    if (request.uri.queryParameters['cancel'] == '1') {
      request.response.statusCode = 409;
      await request.response.close();
      return;
    }
    paths.add(path);
    final response = request.response;
    try {
      if (path.endsWith('/bytes')) {
        if (mode == 'legacy') {
          response.headers.contentType = ContentType.json;
          response.write(jsonEncode(<String, Object?>{
            'assetId': 'asset',
            'ownerId': 'friend',
            'sizeBytes': blockSize,
            'dataBase64': base64Encode(block),
          }));
        } else {
          response.statusCode = 404;
          response.write('{"error":"not_found"}');
        }
      } else if (path.contains('/chunks/')) {
        final index = int.parse(request.uri.pathSegments.last);
        if (mode == 'legacy' || mode == 'missing') {
          response.statusCode = 404;
          response.write('{"error":"not_found"}');
        } else {
          final total = count * blockSize;
          response.headers.contentType = ContentType.binary;
          response.headers.set(
            'x-vrm-offset',
            '${index * blockSize + (mode == 'badOffset' ? 1 : 0)}',
          );
          response.headers.set('x-vrm-size', '${mode == 'badSize' ? total + 1 : total}');
          response.headers.set(
            'x-vrm-chunk-sha256',
            mode == 'badDigest' && index == 1 ? '0' * 64 : blockDigest,
          );
          response.headers.set('x-vrm-sha256', mode == 'badHash' ? '0' * 64 : overallSha);
          if (mode == 'stall' && index == 1) {
            await Future<void>.delayed(const Duration(seconds: 2));
          } else {
            await Future<void>.delayed(chunkDelay);
          }
          if (mode == 'cut' && index == 1) {
            response.headers.contentLength = blockSize;
            response.add(List<int>.filled(1024, 7));
            await response.flush();
            final socket = await response.detachSocket(writeHeaders: false);
            socket.destroy();
            return;
          }
          response.add(mode == 'short' && index == 1 ? const <int>[1] : block);
        }
      } else {
        response.statusCode = 404;
        response.write('{"error":"not_found"}');
      }
    } catch (_) {
      // The client may have cancelled or closed; nothing left to answer.
    }
    try {
      await response.close();
    } catch (_) {}
  }

  Future<List<String>> cacheEntries() async {
    if (!await cacheDir.exists()) return <String>[];
    return (await cacheDir.list().toList()).map((entity) => entity.uri.pathSegments.last).toList()..sort();
  }

  setUp(() async {
    paths.clear();
    mode = '';
    chunkDelay = const Duration(milliseconds: 2);
    cacheDir = await Directory.systemTemp.createTemp('vrm-stream');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(handle);
    connection = HostConnection(Uri.parse('http://127.0.0.1:${server.port}'), 'test');
    service = PublicVrmService(accountId: 'me', api: WorldPublicVrmApi(WorldApi(connection)), cacheDir: cacheDir);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
    await cacheDir.delete(recursive: true);
  });

  for (final sizeMiB in [1, 16, 64]) {
    test('throttled $sizeMiB MiB streams through the chunk route and re-entry verifies the cache', () async {
      final chunks = sizeMiB * 2;
      final ref = await reference(chunks);
      final progress = <VrmDownloadProgress>[];
      final baselineRss = ProcessInfo.currentRss;
      var peakRss = baselineRss;
      final result = await service.resolveFriend(ref, onProgress: (update) {
        progress.add(update);
        final rss = ProcessInfo.currentRss;
        if (rss > peakRss) peakRss = rss;
      });
      expect(result.kind, PublicVrmResolutionKind.downloaded, reason: result.reason);
      expect(result.modelId, ref.modelId);
      expect(progress.length, chunks);
      expect(progress.last.fraction, 1.0);
      expect(paths.length, chunks, reason: 'one bounded GET per chunk');
      expect(paths.first, endsWith('/chunks/0'));
      expect(paths.last, endsWith('/chunks/${chunks - 1}'));
      expect(paths.where((path) => path.endsWith('/bytes')), isEmpty);

      final file = File.fromUri(cacheDir.uri.resolve('${ref.modelId}.glb'));
      expect(await file.length(), ref.sizeBytes);
      final onDisk = await sha256.bind(file.openRead()).first;
      expect(onDisk.toString(), ref.sha256);
      expect(await cacheEntries(), ['${ref.modelId}.glb', 'index.json']);

      // Re-entry requires a single authorization probe before local reuse.
      final reentered = PublicVrmService(
        accountId: 'me',
        api: WorldPublicVrmApi(WorldApi(connection)),
        cacheDir: cacheDir,
      );
      final second = await reentered.resolveFriend(ref);
      expect(second.kind, PublicVrmResolutionKind.cached);
      expect(paths.length, chunks + 1);
      expect(paths.last, paths.first);

      if (sizeMiB == 64) {
        final growth = peakRss - baselineRss;
        // ignore: avoid_print
        print('P2-11 64 MiB peak RSS growth during download: ${(growth / (1024 * 1024)).toStringAsFixed(1)} MiB');
        expect(growth, lessThan(48 * 1024 * 1024), reason: '64 MiB must not be buffered whole (base64+JSON)');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('cancelling between chunks stops the requests and cleans the temporary file', () async {
    final ref = await reference(4);
    final cancellation = VrmDownloadCancellation();
    final progress = <VrmDownloadProgress>[];
    final result = await service.resolveFriend(ref, cancellation: cancellation, onProgress: (update) {
      progress.add(update);
      if (update.chunkIndex == 2) cancellation.cancel();
    });
    expect(result.kind, PublicVrmResolutionKind.fallbackDefault);
    expect(result.reason, 'cancelled');
    expect(progress.length, 2);
    expect(paths.length, 2);
    expect(await cacheEntries(), isEmpty, reason: 'no temp/.glb/index left behind');

    final retry = await service.resolveFriend(ref);
    expect(retry.kind, PublicVrmResolutionKind.downloaded, reason: retry.reason);
  });

  test('cancelling while a chunk request is in flight aborts it and cleans up', () async {
    chunkDelay = const Duration(milliseconds: 400);
    final ref = await reference(3);
    final cancellation = VrmDownloadCancellation();
    final future = service.resolveFriend(ref, cancellation: cancellation);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    cancellation.cancel();
    final result = await future;
    expect(result.kind, PublicVrmResolutionKind.fallbackDefault);
    expect(result.reason, 'cancelled');
    expect(await cacheEntries(), isEmpty);
  });

  test('an interrupted chunk body (connection cut) fails, cleans up and can be retried', () async {
    mode = 'cut';
    final ref = await reference(2);
    final result = await service.resolveFriend(ref);
    expect(result.kind, PublicVrmResolutionKind.fallbackDefault, reason: result.reason);
    expect(await cacheEntries(), isEmpty);
    mode = '';
    final retry = await service.resolveFriend(ref);
    expect(retry.kind, PublicVrmResolutionKind.downloaded, reason: retry.reason);
  });

  test('a stalled chunk times out on the idle budget, not the total transfer', () async {
    final ref = await reference(2);
    final stalled = PublicVrmService(
      accountId: 'me',
      api: WorldPublicVrmApi(WorldApi(connection, vrmChunkIdleTimeout: const Duration(milliseconds: 250))),
      cacheDir: cacheDir,
    );
    mode = 'stall';
    final result = await stalled.resolveFriend(ref);
    expect(result.kind, PublicVrmResolutionKind.fallbackDefault);
    expect(result.reason, contains('timeout'));
    expect(await cacheEntries(), isEmpty);
  });

  for (final broken in ['badDigest', 'badHash', 'short', 'badSize', 'badOffset']) {
    test('$broken chunk is rejected without caching and a retry succeeds', () async {
      mode = broken;
      final ref = await reference(2);
      final result = await service.resolveFriend(ref);
      expect(result.kind, PublicVrmResolutionKind.fallbackDefault, reason: result.reason);
      expect(await cacheEntries(), isEmpty);
      mode = '';
      final retry = await service.resolveFriend(ref);
      expect(retry.kind, PublicVrmResolutionKind.downloaded, reason: retry.reason);
    });
  }

  test('legacy JSON body is used only for small models on old hosts', () async {
    mode = 'legacy';
    final small = await reference(1);
    final smallResult = await service.resolveFriend(small);
    expect(smallResult.kind, PublicVrmResolutionKind.downloaded, reason: smallResult.reason);
    expect(paths, [
      endsWith('/chunks/0'),
      endsWith('/bytes'),
    ]);

    paths.clear();
    final large = await reference(32); // 16 MiB > legacy budget
    final largeResult = await service.resolveFriend(large);
    expect(largeResult.kind, PublicVrmResolutionKind.fallbackDefault);
    expect(largeResult.reason, 'unavailable');
    expect(paths, [endsWith('/chunks/0')], reason: 'big models never use whole-body JSON');

    paths.clear();
    mode = 'missing';
    final missing = await reference(3); // a different model (1.5 MiB) so it is not cached
    expect((await service.resolveFriend(missing)).reason, 'not-friend');
    expect(paths, [endsWith('/chunks/0'), endsWith('/bytes')]);
  });
}
