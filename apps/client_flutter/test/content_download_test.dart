import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/attachments/content_downloader.dart';
import 'package:client_flutter/net/content_download_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

ContentDownloadMetadata _metadata(
  List<int> bytes, {
  String refId = 'ref_test',
  int version = 1,
  int chunkBytes = 4,
  String? sha256Override,
  int? sizeOverride,
  bool downloadOnly = false,
}) => ContentDownloadMetadata(
  refId: refId,
  version: version,
  mime: 'application/octet-stream',
  size: sizeOverride ?? bytes.length,
  sha256: sha256Override ?? _hex(bytes),
  chunkBytes: chunkBytes,
  downloadOnly: downloadOnly,
);

final class _FakeSource implements ContentDownloadSource {
  _FakeSource({required this.metadata, this.bytesAt});

  ContentDownloadMetadata metadata;
  Uint8List? Function(int offset, int length)? bytesAt;
  ContentDownloadMetadata Function(String refId)? metadataFor;
  Future<ContentDownloadChunk> Function(int offset, int length)? onChunk;
  Future<ContentDownloadChunk> Function(
    String refId,
    ContentDownloadMetadata metadata,
    int offset,
    int length,
  )?
  onRefChunk;

  final List<(int, int)> requests = [];
  int metadataCalls = 0;

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) async {
    metadataCalls++;
    return metadataFor?.call(refId) ?? metadata;
  }

  @override
  Future<ContentDownloadChunk> readChunk({
    required String refId,
    required ContentDownloadMetadata metadata,
    required int offset,
    required int length,
    HostReadCancellation? cancellation,
  }) async {
    requests.add((offset, length));
    final refOverride = onRefChunk;
    if (refOverride != null) {
      return refOverride(refId, metadata, offset, length);
    }
    final override = onChunk;
    if (override != null) return override(offset, length);
    return _chunk(metadata, offset, length, bytesAt!(offset, length)!);
  }
}

ContentDownloadChunk _chunk(
  ContentDownloadMetadata metadata,
  int offset,
  int length,
  Uint8List bytes, {
  String? chunkDigestOverride,
}) => ContentDownloadChunk(
  version: metadata.version,
  sha256: metadata.sha256,
  offset: offset,
  length: length,
  bytes: bytes,
  chunkSha256: chunkDigestOverride ?? _hex(bytes),
);

final class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('content-downloader-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  File targetFor(
    String account,
    String refId,
    ContentDownloadMetadata metadata,
  ) => File(
    '${root.path}${Platform.pathSeparator}$account${Platform.pathSeparator}'
    '$refId${Platform.pathSeparator}v${metadata.version}-${metadata.sha256}',
  );

  Future<void> expectStagingGone(String account, String refId) async {
    final refDir = Directory(
      '${root.path}${Platform.pathSeparator}$account${Platform.pathSeparator}$refId',
    );
    expect(await refDir.exists(), isFalse);
  }

  test('downloads multi-chunk content, reports progress and leaves only the final file', () async {
    final bytes = Uint8List.fromList(utf8.encode('0123456789abcdef'));
    final metadata = _metadata(bytes);
    final source = _FakeSource(
      metadata: metadata,
      bytesAt: (offset, length) =>
          Uint8List.sublistView(bytes, offset, offset + length),
    );
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acct-a',
    );
    final progress = <(int, int)>[];
    final task = downloader.start(
      'ref_test',
      onProgress: (r, t) => progress.add((r, t)),
    );
    final file = await task.future;
    expect(await file.readAsBytes(), bytes);
    expect(file.path, targetFor('acct-a', 'ref_test', metadata).path);
    expect(source.requests, [(0, 4), (4, 4), (8, 4), (12, 4)]);
    expect(progress, [(0, 16), (4, 16), (8, 16), (12, 16), (16, 16)]);
    final siblings = await file.parent.list().toList();
    expect(siblings.map((e) => e.uri.pathSegments.last), ['v1-${_hex(bytes)}']);
  });

  test(
    'zero-byte content completes without a chunk request or staging files',
    () async {
      final bytes = Uint8List(0);
      final metadata = _metadata(bytes);
      final source = _FakeSource(
        metadata: metadata,
        bytesAt: (_, _) => throw StateError('no chunk expected'),
      );
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      final file = await downloader.start('ref_test').future;
      expect(await file.readAsBytes(), isEmpty);
      expect(source.requests, isEmpty);
      final siblings = await file.parent.list().toList();
      expect(siblings.map((e) => e.uri.pathSegments.last), [
        'v1-${_hex(bytes)}',
      ]);
    },
  );

  test('rejects content above 128 MiB before creating staging', () async {
    const tooLarge = ContentDownloadLimits.maxBytes + 1;
    final metadata = _metadata(
      const [],
      sizeOverride: tooLarge,
      sha256Override: '0' * 64,
    );
    final source = _FakeSource(metadata: metadata);
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acct-a',
    );
    await expectLater(
      downloader.start('ref_test').future,
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.tooLarge,
        ),
      ),
    );
    expect(source.requests, isEmpty);
    await expectStagingGone('acct-a', 'ref_test');
  });

  test(
    'accepts a file exactly at 128 MiB and verifies its whole digest',
    () async {
      const size = ContentDownloadLimits.maxBytes;
      const chunk = 1024 * 1024;
      final sink = _DigestSink();
      final hasher = sha256.startChunkedConversion(sink);
      final zeros = Uint8List(chunk);
      for (var i = 0; i < size ~/ chunk; i++) {
        hasher.add(zeros);
      }
      hasher.close();
      final digest = sink.value.toString();
      final metadata = ContentDownloadMetadata(
        refId: 'ref_test',
        version: 1,
        mime: 'application/octet-stream',
        size: size,
        sha256: digest,
        chunkBytes: chunk,
        downloadOnly: false,
      );
      final source = _FakeSource(
        metadata: metadata,
        bytesAt: (offset, length) => Uint8List(length),
      );
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      final file = await downloader.start('ref_test').future;
      expect(await file.length(), size);
      expect(_hex(await file.readAsBytes()), digest);
      expect(source.requests, hasLength(128));
      final siblings = await file.parent.list().toList();
      expect(siblings.map((e) => e.uri.pathSegments.last), ['v1-$digest']);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'resumes after a slow-network disconnect, discarding an uncommitted tail',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(20, (i) => i + 1));
      final metadata = _metadata(bytes);
      var fail = true;
      final source = _FakeSource(
        metadata: metadata,
        bytesAt: (o, l) => Uint8List.sublistView(bytes, o, o + l),
      );
      source.onChunk = (offset, length) async {
        if (fail && offset >= 8) {
          throw const ContentDownloadException(
            ContentDownloadFailure.network,
            'slow network disconnected',
          );
        }
        return _chunk(
          metadata,
          offset,
          length,
          Uint8List.sublistView(bytes, offset, offset + length),
        );
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      await expectLater(
        downloader.start('ref_test').future,
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.network,
          ),
        ),
      );
      final target = targetFor('acct-a', 'ref_test', metadata);
      final part = File('${target.path}.part');
      expect(await part.exists(), isTrue);
      expect(await part.length(), 8);
      // Simulate an uncommitted suffix left by a crash; resume must drop it.
      await part.writeAsBytes([99, 98, 97], mode: FileMode.append);

      fail = false;
      source.requests.clear();
      final verified = <(int, int)>[];
      final resumed = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
        onVerifyRetained: (r, t) => verified.add((r, t)),
      );
      final file = await resumed.start('ref_test').future;
      expect(await file.readAsBytes(), bytes);
      expect(source.requests, [(8, 4), (12, 4), (16, 4)]);
      expect(verified, [(8, 20)]);
      final siblings = await file.parent.list().toList();
      expect(siblings.map((e) => e.uri.pathSegments.last), [
        'v1-${_hex(bytes)}',
      ]);
    },
  );

  test(
    'resume re-hashes committed chunks and refetches from a corrupted chunk',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 10));
      final metadata = _metadata(bytes);
      var fail = true;
      final source = _FakeSource(
        metadata: metadata,
        bytesAt: (o, l) => Uint8List.sublistView(bytes, o, o + l),
      );
      source.onChunk = (offset, length) async {
        if (fail && offset >= 8) {
          throw const ContentDownloadException(
            ContentDownloadFailure.network,
            'disconnected',
          );
        }
        return _chunk(
          metadata,
          offset,
          length,
          Uint8List.sublistView(bytes, offset, offset + length),
        );
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      await expectLater(
        downloader.start('ref_test').future,
        throwsA(isA<ContentDownloadException>()),
      );
      final target = targetFor('acct-a', 'ref_test', metadata);
      final part = File('${target.path}.part');
      final damaged = await part.readAsBytes();
      damaged[1] ^= 0xff; // Corrupt the first committed chunk.
      await part.writeAsBytes(damaged, flush: true);

      fail = false;
      source.requests.clear();
      final file = await downloader.start('ref_test').future;
      expect(await file.readAsBytes(), bytes);
      expect(source.requests, [(0, 4), (4, 4), (8, 4), (12, 4)]);
    },
  );

  test(
    'wrong chunk digest purges staging and reports digestMismatch',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(16, (i) => i));
      final metadata = _metadata(bytes);
      final source = _FakeSource(metadata: metadata);
      source.onChunk = (offset, length) async {
        final good = Uint8List.sublistView(bytes, offset, offset + length);
        if (offset == 8) {
          final bad = Uint8List.fromList(good)..[0] ^= 0x55;
          return _chunk(
            metadata,
            offset,
            length,
            bad,
            chunkDigestOverride: _hex(good),
          );
        }
        return _chunk(metadata, offset, length, good);
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      await expectLater(
        downloader.start('ref_test').future,
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.digestMismatch,
          ),
        ),
      );
      await expectStagingGone('acct-a', 'ref_test');
    },
  );

  test(
    'whole-file digest mismatch removes partial bytes and final target',
    () async {
      final bytes = Uint8List.fromList(utf8.encode('wrong whole digest'));
      final metadata = _metadata(bytes, sha256Override: 'a' * 64);
      final source = _FakeSource(
        metadata: metadata,
        bytesAt: (o, l) => Uint8List.sublistView(bytes, o, o + l),
      );
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      await expectLater(
        downloader.start('ref_test').future,
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.digestMismatch,
          ),
        ),
      );
      await expectStagingGone('acct-a', 'ref_test');
    },
  );

  test(
    'explicit cancel aborts an in-flight chunk and removes staging',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final metadata = _metadata(bytes);
      final secondChunk = Completer<ContentDownloadChunk>();
      final source = _FakeSource(metadata: metadata);
      source.onChunk = (offset, length) async {
        if (offset == 4) return secondChunk.future;
        return _chunk(
          metadata,
          offset,
          length,
          Uint8List.sublistView(bytes, offset, offset + length),
        );
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      final task = downloader.start('ref_test');
      while (source.requests.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      task.cancel();
      secondChunk.complete(
        _chunk(metadata, 4, 4, Uint8List.sublistView(bytes, 4, 8)),
      );
      await expectLater(
        task.future,
        throwsA(
          isA<ContentDownloadException>().having(
            (e) => e.failure,
            'failure',
            ContentDownloadFailure.cancelled,
          ),
        ),
      );
      await expectStagingGone('acct-a', 'ref_test');
    },
  );

  test('mid-download revocation purges the resumable partial', () async {
    final bytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
    final metadata = _metadata(bytes);
    var revoke = false;
    final source = _FakeSource(
      metadata: metadata,
      bytesAt: (o, l) => Uint8List.sublistView(bytes, o, o + l),
    );
    source.onChunk = (offset, length) async {
      if (offset >= 8 && !revoke) {
        throw const ContentDownloadException(
          ContentDownloadFailure.network,
          'disconnected',
        );
      }
      if (revoke) {
        throw const ContentDownloadException(
          ContentDownloadFailure.revoked,
          'revoked',
        );
      }
      return _chunk(
        metadata,
        offset,
        length,
        Uint8List.sublistView(bytes, offset, offset + length),
      );
    };
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acct-a',
    );
    await expectLater(
      downloader.start('ref_test').future,
      throwsA(isA<ContentDownloadException>()),
    );
    revoke = true;
    await expectLater(
      downloader.start('ref_test').future,
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.revoked,
        ),
      ),
    );
    await expectStagingGone('acct-a', 'ref_test');
  });

  test(
    'a new content version discards old partials and downloads fresh bytes',
    () async {
      final first = Uint8List.fromList(List<int>.generate(16, (i) => i));
      final second = Uint8List.fromList(List<int>.generate(12, (i) => 100 + i));
      final firstMeta = _metadata(first);
      final secondMeta = _metadata(second, version: 2);
      var fail = true;
      final source = _FakeSource(
        metadata: firstMeta,
        bytesAt: (o, l) => Uint8List.sublistView(first, o, o + l),
      );
      source.onChunk = (offset, length) async {
        if (fail && offset >= 8) {
          throw const ContentDownloadException(
            ContentDownloadFailure.network,
            'disconnected',
          );
        }
        return _chunk(
          source.metadata,
          offset,
          length,
          offset < first.length
              ? Uint8List.sublistView(first, offset, offset + length)
              : Uint8List.sublistView(
                  second,
                  offset - first.length,
                  offset - first.length + length,
                ),
        );
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      await expectLater(
        downloader.start('ref_test').future,
        throwsA(isA<ContentDownloadException>()),
      );
      fail = false;
      source.metadata = secondMeta;
      source.bytesAt = (o, l) => Uint8List.sublistView(second, o, o + l);
      source.onChunk = (offset, length) async => _chunk(
        secondMeta,
        offset,
        length,
        Uint8List.sublistView(second, offset, offset + length),
      );
      source.requests.clear();
      final file = await downloader.start('ref_test').future;
      expect(await file.readAsBytes(), second);
      expect(source.requests, [(0, 4), (4, 4), (8, 4)]);
      final siblings = await file.parent.list().toList();
      expect(siblings.map((e) => e.uri.pathSegments.last), [
        'v2-${_hex(second)}',
      ]);
    },
  );

  test('account switch cancels old work, removes old files and isolates the new account', () async {
    final oldBytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
    final newBytes = Uint8List.fromList(utf8.encode('new account bytes'));
    final oldMeta = _metadata(oldBytes);
    final newMeta = _metadata(newBytes);
    final blocked = Completer<ContentDownloadChunk>();
    final source = _FakeSource(metadata: oldMeta);
    source.onChunk = (offset, length) async {
      if (offset == 4) return blocked.future;
      return _chunk(
        source.metadata,
        offset,
        length,
        Uint8List.sublistView(oldBytes, offset, offset + length),
      );
    };
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acct-a',
    );
    final otherMeta = _metadata(oldBytes, refId: 'ref_other');
    source.metadata = otherMeta;
    source.onChunk = (offset, length) async => _chunk(
      source.metadata,
      offset,
      length,
      Uint8List.sublistView(oldBytes, offset, offset + length),
    );
    final oldFirst = await downloader.start('ref_other').future;
    expect(await oldFirst.readAsBytes(), oldBytes);

    // Only the ref_test transfer must block; otherwise the auxiliary transfer
    // would also stop at offset 4 and the test would never reach the switch.
    source.metadata = oldMeta;
    source.onChunk = (offset, length) async {
      if (offset == 4) return blocked.future;
      return _chunk(
        oldMeta,
        offset,
        length,
        Uint8List.sublistView(oldBytes, offset, offset + length),
      );
    };
    source.requests.clear();
    final oldTask = downloader.start('ref_test');
    while (source.requests.where((r) => r.$1 == 4).isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final switching = downloader.switchAccount('acct-b');
    blocked.complete(
      _chunk(oldMeta, 4, 4, Uint8List.sublistView(oldBytes, 4, 8)),
    );
    await expectLater(
      oldTask.future,
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.cancelled,
        ),
      ),
    );
    await switching;
    expect(downloader.activeAccountId, 'acct-b');
    expect(
      await Directory('${root.path}${Platform.pathSeparator}acct-a').exists(),
      isFalse,
    );
    await expectStagingGone('acct-a', 'ref_test');

    source.metadata = newMeta;
    source.onChunk = (offset, length) async => _chunk(
      newMeta,
      offset,
      length,
      Uint8List.sublistView(newBytes, offset, offset + length),
    );
    final file = await downloader.start('ref_test').future;
    expect(await file.readAsBytes(), newBytes);
    expect(
      file.path,
      contains('${Platform.pathSeparator}acct-b${Platform.pathSeparator}'),
    );
  });

  test(
    'concurrent starts for one reference are serialized without duplicate work',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final metadata = _metadata(bytes);
      final source = _FakeSource(metadata: metadata);
      source.onChunk = (offset, length) async {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        return _chunk(
          metadata,
          offset,
          length,
          Uint8List.sublistView(bytes, offset, offset + length),
        );
      };
      final downloader = ContentDownloader(
        root: root,
        source: source,
        accountId: 'acct-a',
      );
      final first = downloader.start('ref_test');
      final second = downloader.start('ref_test');
      final files = await Future.wait([first.future, second.future]);
      expect(await files[0].readAsBytes(), bytes);
      expect(files[1].path, files[0].path);
      expect(source.metadataCalls, 2);
      expect(source.requests, [(0, 4), (4, 4), (8, 4), (12, 4)]);
      final siblings = await files[0].parent.list().toList();
      expect(siblings.map((e) => e.uri.pathSegments.last), [
        'v1-${_hex(bytes)}',
      ]);
    },
  );

  test('at most three distinct transfers run; queued cancellation and completion release slots', () async {
    final bytes = Uint8List.fromList(List<int>.generate(8, (i) => i + 1));
    final baseMetadata = _metadata(bytes);
    final source = _FakeSource(metadata: baseMetadata);
    source.metadataFor = (refId) => _metadata(bytes, refId: refId);
    final gate = Completer<void>();
    final started = <String>{};
    var release = false;
    source.onRefChunk = (refId, metadata, offset, length) async {
      if (!release && offset == 0) {
        started.add(refId);
        await gate.future;
      }
      return _chunk(
        metadata,
        offset,
        length,
        Uint8List.sublistView(bytes, offset, offset + length),
      );
    };
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acct-a',
    );
    final tasks = [
      for (var i = 1; i <= 4; i++) downloader.start('ref_pool_$i'),
    ];
    while (started.length < 3) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final callsWithThreeActive = source.metadataCalls;
    tasks[3].cancel();
    release = true;
    gate.complete();
    final files = await Future.wait([
      for (var i = 0; i < 3; i++) tasks[i].future,
    ]);
    await expectLater(
      tasks[3].future,
      throwsA(
        isA<ContentDownloadException>().having(
          (e) => e.failure,
          'failure',
          ContentDownloadFailure.cancelled,
        ),
      ),
    );
    expect(callsWithThreeActive, 3);
    expect(source.metadataCalls, 3);
    expect(started, {'ref_pool_1', 'ref_pool_2', 'ref_pool_3'});
    for (final file in files) {
      expect(await file.readAsBytes(), bytes);
    }
    await expectStagingGone('acct-a', 'ref_pool_4');
  });
}
