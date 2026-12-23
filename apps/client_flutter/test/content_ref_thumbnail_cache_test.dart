import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:client_flutter/attachments/content_ref_thumbnail_cache.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:flutter_test/flutter_test.dart';

ContentRefView _view(int index, {int revision = 1}) => ContentRefView.fromItem(
  MyAttachmentItem.fromJson(<String, Object?>{
    'refId': 'ref_thumb_${index.toString().padLeft(2, '0')}',
    'sourceKind': 'message',
    'sourceId': 'src_$index',
    'slot': 'attachment',
    'scopeId': 'conv_1',
    'attachmentId': 'att_$index',
    'kind': 'image',
    'mime': 'image/png',
    'size': 100,
    'revision': revision,
    'contentVersion': 1,
    'createdAt': '2026-12-21T01:00:00.000000Z',
  }),
);

Uint8List _bytes(int length, [int fill = 7]) =>
    Uint8List.fromList(List<int>.filled(length, fill));

ContentRefThumbnailDimensions _dims(int width, int height) =>
    ContentRefThumbnailDimensions(width: width, height: height);

void main() {
  test('cache key is accountId|refId|revision|sizeBucket and budgets are the agreed values', () {
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(1),
      decode: (_) async => _dims(10, 10),
    );
    expect(
      cache.keyFor(_view(0, revision: 3)),
      'acc_1|ref_thumb_00|3|480',
    );
    expect(ContentRefThumbnailCache.targetLogicalPx, 480);
    expect(ContentRefThumbnailCache.maxEntries, 10);
    expect(ContentRefThumbnailCache.maxDecodedBytes, 16 * 1024 * 1024);
    expect(ContentRefThumbnailCache.maxDecodeConcurrency, 2);
    expect(ContentRefThumbnailCache.maxInputBytes, 8 * 1024 * 1024);
    expect(
      ContentRefThumbnailCache.maxDecodedPixels,
      ContentRefThumbnailCache.maxDecodedBytes ~/ 4,
    );
  });

  test('serves a hit from cache without refetching and reports decoded budget', () async {
    var fetches = 0;
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async {
        fetches++;
        return _bytes(32);
      },
      decode: (_) async => _dims(480, 320),
    );
    final view = _view(0);
    expect(cache.entryFor(view).phase, ContentRefThumbnailPhase.idle);

    final entry = await cache.load(view);
    expect(entry.phase, ContentRefThumbnailPhase.ready);
    expect(entry.bytes, isNotNull);
    expect(entry.width, 480);
    expect(entry.height, 320);
    expect(entry.pixels, 480 * 320);
    expect(entry.decodedBytes, 480 * 320 * 4);
    expect(cache.length, 1);
    expect(cache.totalDecodedBytes, 480 * 320 * 4);
    expect(cache.totalEncodedBytes, 32);

    final again = await cache.load(view);
    expect(again.phase, ContentRefThumbnailPhase.ready);
    expect(fetches, 1);
    expect(cache.length, 1);
  });

  test('keeps at most 10 entries and evicts the least recently used', () async {
    final evicted = <String>[];
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(16),
      decode: (_) async => _dims(10, 10),
      onEvicted: (entry) {
        expect(entry.isReady, isTrue);
        evicted.add(entry.bytes!.length.toString());
      },
    );
    for (var i = 0; i < 10; i++) {
      await cache.load(_view(i));
    }
    expect(cache.length, 10);
    expect(cache.entryFor(_view(0)).isReady, isTrue);
    // Touch 0 so 1 becomes the least recently used.
    await cache.load(_view(0));
    expect(evicted, isEmpty);

    await cache.load(_view(10));
    expect(cache.length, 10);
    expect(cache.entryFor(_view(10)).isReady, isTrue);
    expect(cache.entryFor(_view(0)).isReady, isTrue);
    expect(cache.entryFor(_view(1)).phase, ContentRefThumbnailPhase.idle);
    expect(evicted, hasLength(1));
  });

  test('enforces the 16 MiB decoded-byte budget across entries', () async {
    // 1000x900 = 900,000 px, within the single-item cap (921,600) but 3.6 MB
    // decoded each: five would be 18 MB > 16 MiB.
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(16),
      decode: (_) async => _dims(1000, 900),
    );
    for (var i = 0; i < 5; i++) {
      final entry = await cache.load(_view(i));
      expect(entry.phase, ContentRefThumbnailPhase.ready, reason: 'item $i');
    }
    expect(cache.length, 4);
    expect(
      cache.totalDecodedBytes,
      lessThanOrEqualTo(ContentRefThumbnailCache.maxDecodedBytes),
    );
    expect(cache.entryFor(_view(0)).phase, ContentRefThumbnailPhase.idle);
    expect(cache.entryFor(_view(4)).isReady, isTrue);
  });

  test('enforces the retained encoded-byte budget too', () async {
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(6 * 1024 * 1024),
      decode: (_) async => _dims(8, 8),
    );
    for (var i = 0; i < 3; i++) {
      final entry = await cache.load(_view(i));
      expect(entry.phase, ContentRefThumbnailPhase.ready);
    }
    expect(cache.length, 2);
    expect(
      cache.totalEncodedBytes,
      lessThanOrEqualTo(ContentRefThumbnailCache.maxRetainedEncodedBytes),
    );
    expect(cache.entryFor(_view(0)).phase, ContentRefThumbnailPhase.idle);
  });

  test('rejects input bytes over 8 MiB honestly without decoding', () async {
    var decodes = 0;
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(ContentRefThumbnailCache.maxInputBytes + 1),
      decode: (_) async {
        decodes++;
        return _dims(10, 10);
      },
    );
    final entry = await cache.load(_view(0));
    expect(entry.phase, ContentRefThumbnailPhase.failed);
    expect(entry.failure, ContentRefThumbnailFailure.oversizedInput);
    expect(entry.message, contains('8 MiB'));
    expect(decodes, 0);
    expect(cache.length, 1);
    expect(cache.totalDecodedBytes, 0);
    expect(cache.totalEncodedBytes, 0);
  });

  test('rejects decoded images beyond the pixel budget', () async {
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(64),
      decode: (_) async => _dims(480, 480 * 5), // 1,152,000 px > 921,600
    );
    final entry = await cache.load(_view(0));
    expect(entry.phase, ContentRefThumbnailPhase.failed);
    expect(entry.failure, ContentRefThumbnailFailure.oversizedImage);
    expect(cache.totalDecodedBytes, 0);
  });

  test('maps fetch/decode failures and keeps failed entries until explicit retry', () async {
    var mode = 0;
    var fetches = 0;
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (ref) async {
        fetches++;
        switch (mode) {
          case 0:
            throw const ContentRefThumbnailFetchException(
              ContentRefThumbnailFailure.denied,
              '内容不可用或无权查看',
            );
          case 1:
            return _bytes(10);
          default:
            return _bytes(10);
        }
      },
      decode: (_) async {
        if (mode == 2) throw const FormatException('bad image');
        return _dims(20, 20);
      },
    );
    final view = _view(0);
    final denied = await cache.load(view);
    expect(denied.phase, ContentRefThumbnailPhase.failed);
    expect(denied.failure, ContentRefThumbnailFailure.denied);
    // A second load does not implicitly retry a settled failure.
    final again = await cache.load(view);
    expect(again.phase, ContentRefThumbnailPhase.failed);
    expect(fetches, 1);

    mode = 1;
    final ok = await cache.retry(view);
    expect(ok.phase, ContentRefThumbnailPhase.ready);
    expect(fetches, 2);

    // Decode failure on a new reference is reported as invalid, not thrown.
    mode = 2;
    final bad = await cache.load(_view(1));
    expect(bad.phase, ContentRefThumbnailPhase.failed);
    expect(bad.failure, ContentRefThumbnailFailure.invalid);
  });

  test('limits decode concurrency to 2 and runs the rest in order', () async {
    final decoders = <Completer<ContentRefThumbnailDimensions>>[];
    var active = 0;
    var maxActive = 0;
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(8),
      decode: (_) {
        active++;
        maxActive = math.max(maxActive, active);
        final completer = Completer<ContentRefThumbnailDimensions>();
        decoders.add(completer);
        return completer.future.whenComplete(() => active--);
      },
    );
    final futures = <Future<ContentRefThumbnailEntry>>[
      for (var i = 0; i < 4; i++) cache.load(_view(i)),
    ];
    await pumpEventQueue();
    expect(decoders, hasLength(2));
    expect(maxActive, 2);

    decoders[0].complete(_dims(10, 10));
    await pumpEventQueue();
    expect(decoders, hasLength(3));

    decoders[1].complete(_dims(10, 10));
    await pumpEventQueue();
    expect(decoders, hasLength(4));

    decoders[2].complete(_dims(10, 10));
    decoders[3].complete(_dims(10, 10));
    final entries = await Future.wait(futures);
    expect(entries.every((entry) => entry.isReady), isTrue);
    expect(maxActive, 2);
    expect(cache.length, 4);
  });

  test('deduplicates concurrent loads of the same key into one fetch', () async {
    var fetches = 0;
    final gate = Completer<Uint8List>();
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) {
        fetches++;
        return gate.future;
      },
      decode: (_) async => _dims(10, 10),
    );
    final view = _view(0);
    final a = cache.load(view);
    final b = cache.load(view);
    gate.complete(_bytes(20));
    final results = await Future.wait(<Future<ContentRefThumbnailEntry>>[a, b]);
    expect(fetches, 1);
    expect(results.every((entry) => entry.isReady), isTrue);
  });

  test('clear() drops entries/budgets and ignores late completions; switchAccount clears only on change', () async {
    final gate = Completer<Uint8List>();
    var block = false;
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async {
        if (block) return gate.future;
        return _bytes(24);
      },
      decode: (_) async => _dims(30, 30),
    );
    await cache.load(_view(0));
    await cache.load(_view(1));
    expect(cache.length, 2);

    // A switched account can never hit the old account's entries.
    cache.switchAccount('acc_1');
    expect(cache.length, 2);
    cache.switchAccount('acc_2');
    expect(cache.length, 0);
    expect(cache.totalDecodedBytes, 0);
    expect(cache.totalEncodedBytes, 0);
    expect(cache.keyFor(_view(0)), 'acc_2|ref_thumb_00|1|480');

    // A load in flight during clear() must not repopulate the cache.
    block = true;
    final pending = cache.load(_view(2));
    await pumpEventQueue();
    cache.clear();
    gate.complete(_bytes(24));
    await pending;
    await pumpEventQueue();
    expect(cache.length, 0);
    expect(cache.entryFor(_view(2)).phase, ContentRefThumbnailPhase.idle);
  });

  test('evictRef removes every revision of one reference but keeps others', () async {
    final cache = ContentRefThumbnailCache(
      accountId: 'acc_1',
      fetch: (_) async => _bytes(12),
      decode: (_) async => _dims(12, 12),
    );
    await cache.load(_view(0, revision: 1));
    await cache.load(_view(0, revision: 2));
    await cache.load(_view(1, revision: 1));
    expect(cache.length, 3);

    cache.evictRef('ref_thumb_00');
    expect(cache.length, 1);
    expect(cache.entryFor(_view(0, revision: 1)).phase, ContentRefThumbnailPhase.idle);
    expect(cache.entryFor(_view(0, revision: 2)).phase, ContentRefThumbnailPhase.idle);
    expect(cache.entryFor(_view(1, revision: 1)).isReady, isTrue);
  });
}
