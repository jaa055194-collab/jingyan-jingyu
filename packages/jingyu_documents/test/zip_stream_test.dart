import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_documents/src/errors.dart';
import 'package:jingyu_documents/src/zip_stream.dart';
import 'package:test/test.dart';

List<int> collect(Iterable<List<int>> chunks) {
  final out = <int>[];
  for (final chunk in chunks) {
    out.addAll(chunk);
  }
  return out;
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Deterministic xorshift bytes that are close to incompressible.
Uint8List noiseBytes(int length, [int seed = 0x12345678]) {
  final out = Uint8List(length);
  var x = seed & 0xFFFFFFFF;
  for (var i = 0; i < length; i++) {
    x ^= (x << 13) & 0xFFFFFFFF;
    x ^= x >> 17;
    x ^= (x << 5) & 0xFFFFFFFF;
    x &= 0xFFFFFFFF;
    out[i] = x & 0xFF;
  }
  return out;
}

/// Splits [data] into fixed-size pieces (last piece shorter); non-empty only.
Iterable<List<int>> chunked(List<int> data, int size) sync* {
  for (var start = 0; start < data.length; start += size) {
    final end = start + size < data.length ? start + size : data.length;
    yield data.sublist(start, end);
  }
}

final String _text = 'Plan 1: 鲸言鲸语 streaming ZIP & <xml> "quotes" ' * 80;
final List<int> _textBytes = utf8.encode(_text);
final Uint8List _noise = noiseBytes(150000);
final List<int> _storedBytes = noiseBytes(4096, 0xABCDEF01);

/// Fresh [ZipEntry] list with fresh lazy content iterables for every call.
List<ZipEntry> buildEntries() => [
  ZipEntry('word/document.xml', chunked(_textBytes, 997)),
  ZipEntry('binary/data.bin', chunked(_noise, 1024)),
  ZipEntry('中文/说明 1.txt', chunked(utf8.encode('中文文件名 & UTF-8 内容'), 3)),
  ZipEntry('empty.txt', const []),
  ZipEntry('stored.bin', chunked(_storedBytes, 100), compress: false),
];

Map<String, List<int>> expectedContents() => {
  'word/document.xml': _textBytes,
  'binary/data.bin': _noise,
  '中文/说明 1.txt': utf8.encode('中文文件名 & UTF-8 内容'),
  'empty.txt': const [],
  'stored.bin': _storedBytes,
};

final class CentralEntry {
  CentralEntry({
    required this.name,
    required this.flags,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localOffset,
    required this.versionMadeBy,
    required this.versionNeeded,
  });

  final String name;
  final int flags;
  final int method;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
  final int versionMadeBy;
  final int versionNeeded;
}

/// Minimal independent parser for the ZIP central directory / EOCD, used to
/// assert the exact on-disk layout instead of only trusting a decoder.
({List<CentralEntry> entries, int cdOffset, int cdSize, int eocdOffset})
parseCentralDirectory(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final eocdOffset = bytes.length - 22;
  expect(
    data.getUint32(eocdOffset, Endian.little),
    0x06054b50,
    reason: 'EOCD signature at end of archive (no archive comment)',
  );
  expect(
    data.getUint16(eocdOffset + 4, Endian.little),
    0,
    reason: 'disk number',
  );
  expect(data.getUint16(eocdOffset + 6, Endian.little), 0, reason: 'cd disk');
  final diskEntries = data.getUint16(eocdOffset + 8, Endian.little);
  final totalEntries = data.getUint16(eocdOffset + 10, Endian.little);
  final cdSize = data.getUint32(eocdOffset + 12, Endian.little);
  final cdOffset = data.getUint32(eocdOffset + 16, Endian.little);
  expect(diskEntries, totalEntries);
  expect(
    data.getUint16(eocdOffset + 20, Endian.little),
    0,
    reason: 'comment len',
  );
  expect(
    cdOffset + cdSize,
    eocdOffset,
    reason: 'central directory ends at EOCD',
  );

  var pos = cdOffset;
  final entries = <CentralEntry>[];
  for (var i = 0; i < totalEntries; i++) {
    expect(
      data.getUint32(pos, Endian.little),
      0x02014b50,
      reason: 'central directory signature #$i',
    );
    final versionMadeBy = data.getUint16(pos + 4, Endian.little);
    final versionNeeded = data.getUint16(pos + 6, Endian.little);
    final flags = data.getUint16(pos + 8, Endian.little);
    final method = data.getUint16(pos + 10, Endian.little);
    final time = data.getUint16(pos + 12, Endian.little);
    final date = data.getUint16(pos + 14, Endian.little);
    final crc = data.getUint32(pos + 16, Endian.little);
    final csize = data.getUint32(pos + 20, Endian.little);
    final usize = data.getUint32(pos + 24, Endian.little);
    final nameLen = data.getUint16(pos + 28, Endian.little);
    final extraLen = data.getUint16(pos + 30, Endian.little);
    final commentLen = data.getUint16(pos + 32, Endian.little);
    final diskStart = data.getUint16(pos + 34, Endian.little);
    final internalAttrs = data.getUint16(pos + 36, Endian.little);
    final externalAttrs = data.getUint32(pos + 38, Endian.little);
    final localOffset = data.getUint32(pos + 42, Endian.little);
    final name = utf8.decode(bytes.sublist(pos + 46, pos + 46 + nameLen));
    expect(versionMadeBy, 0x0014, reason: 'version made by (2.0, DOS)');
    expect(versionNeeded, 20);
    expect(flags, 0x0808, reason: 'UTF-8 names + data descriptor');
    expect(time, 0, reason: 'fixed 00:00:00');
    expect(date, 0x0021, reason: 'fixed 1980-01-01');
    expect(extraLen, 0, reason: 'no extra fields');
    expect(commentLen, 0, reason: 'no entry comments');
    expect(diskStart, 0);
    expect(internalAttrs, 0);
    expect(externalAttrs, 0);
    entries.add(
      CentralEntry(
        name: name,
        flags: flags,
        method: method,
        crc: crc,
        compressedSize: csize,
        uncompressedSize: usize,
        localOffset: localOffset,
        versionMadeBy: versionMadeBy,
        versionNeeded: versionNeeded,
      ),
    );
    pos += 46 + nameLen + extraLen + commentLen;
  }
  expect(pos, cdOffset + cdSize, reason: 'central directory size');
  return (
    entries: entries,
    cdOffset: cdOffset,
    cdSize: cdSize,
    eocdOffset: eocdOffset,
  );
}

void main() {
  group('crc32', () {
    test('matches the standard check vector', () {
      expect(crc32(ascii.encode('123456789')), 0xCBF43926);
      expect(crc32(const []), 0);
    });

    test('incremental updates equal a one-shot checksum', () {
      final all = noiseBytes(5000, 7);
      expect(crc32(all), crc32Update(0, all));
      for (final split in [1, 2, 3, 64, 999, 4999]) {
        var crc = 0;
        for (var start = 0; start < all.length; start += split) {
          final end = start + split < all.length ? start + split : all.length;
          crc = crc32Update(crc, all.sublist(start, end));
        }
        expect(crc, crc32(all), reason: 'split=$split');
      }
    });
  });

  group('writeZipBytes', () {
    test('produces a standard archive readable by package:archive', () {
      final bytes = collect(writeZipBytes(buildEntries()));
      final archive = ZipDecoder().decodeBytes(bytes, verify: true);
      final expected = expectedContents();
      expect(
        archive.files.map((file) => file.name).toList(),
        expected.keys.toList(),
        reason: 'entry order is stable',
      );
      expect(archive.files.length, 5);
      for (final file in archive.files) {
        expect(
          List<int>.from(file.content),
          expected[file.name],
          reason: 'round-trip content of ${file.name}',
        );
        expect(file.isFile, isTrue);
      }
    });

    test(
      'layout: data descriptors, central directory and EOCD are consistent',
      () {
        final bytes = Uint8List.fromList(
          collect(writeZipBytes(buildEntries())),
        );
        final data = ByteData.sublistView(bytes);
        final central = parseCentralDirectory(bytes);
        final expected = expectedContents();
        expect(central.entries.length, 5);

        var expectedOffset = 0;
        for (final entry in central.entries) {
          final content = expected[entry.name]!;
          final nameBytes = utf8.encode(entry.name);
          expect(
            entry.localOffset,
            expectedOffset,
            reason: 'entries are tightly packed in insertion order',
          );
          expect(entry.method, entry.name == 'stored.bin' ? 0 : 8);
          expect(entry.crc, crc32(content), reason: 'CRC of ${entry.name}');
          expect(
            entry.uncompressedSize,
            content.length,
            reason: 'uncompressed size of ${entry.name}',
          );

          // Local header: data-descriptor form (bit 3), zero crc/sizes.
          final local = entry.localOffset;
          expect(data.getUint32(local, Endian.little), 0x04034b50);
          expect(data.getUint16(local + 4, Endian.little), 20);
          expect(data.getUint16(local + 6, Endian.little), 0x0808);
          expect(data.getUint16(local + 8, Endian.little), entry.method);
          expect(data.getUint16(local + 10, Endian.little), 0);
          expect(data.getUint16(local + 12, Endian.little), 0x0021);
          expect(
            data.getUint32(local + 14, Endian.little),
            0,
            reason: 'local crc is zero when bit 3 is set',
          );
          expect(data.getUint32(local + 18, Endian.little), 0);
          expect(data.getUint32(local + 22, Endian.little), 0);
          final nameLen = data.getUint16(local + 26, Endian.little);
          expect(nameLen, nameBytes.length);
          expect(
            data.getUint16(local + 28, Endian.little),
            0,
            reason: 'no local extra field',
          );
          expect(
            bytes.sublist(local + 30, local + 30 + nameLen),
            nameBytes,
            reason: 'UTF-8 entry name bytes',
          );

          // 16-byte data descriptor directly after the compressed data.
          final descriptor = local + 30 + nameLen + entry.compressedSize;
          expect(data.getUint32(descriptor, Endian.little), 0x08074b50);
          expect(data.getUint32(descriptor + 4, Endian.little), entry.crc);
          expect(
            data.getUint32(descriptor + 8, Endian.little),
            entry.compressedSize,
          );
          expect(
            data.getUint32(descriptor + 12, Endian.little),
            entry.uncompressedSize,
          );
          expectedOffset = descriptor + 16;
        }
        expect(
          expectedOffset,
          central.cdOffset,
          reason: 'central directory starts right after the last descriptor',
        );
        expect(central.eocdOffset, bytes.length - 22);
        expect(
          bytes.length,
          central.eocdOffset + 22,
          reason: 'no trailing bytes after EOCD',
        );

        // Deflate is really used: compressible text shrinks.
        final textEntry = central.entries.firstWhere(
          (entry) => entry.name == 'word/document.xml',
        );
        expect(textEntry.compressedSize, lessThan(textEntry.uncompressedSize));
        // Stored entry keeps its exact size and method 0.
        final stored = central.entries.firstWhere(
          (entry) => entry.name == 'stored.bin',
        );
        expect(stored.compressedSize, stored.uncompressedSize);
        expect(stored.method, 0);
        // Empty file still has a valid (small) deflate stream and zero CRC.
        final empty = central.entries.firstWhere(
          (entry) => entry.name == 'empty.txt',
        );
        expect(empty.uncompressedSize, 0);
        expect(empty.crc, 0);
        expect(empty.compressedSize, greaterThan(0));
      },
    );

    test('is deterministic: same entries -> identical bytes and SHA-256', () {
      final first = collect(writeZipBytes(buildEntries()));
      final second = collect(writeZipBytes(buildEntries()));
      expect(sha256Hex(first), sha256Hex(second));
      expect(second, first);
      // An empty archive is also deterministic.
      final emptyZip = collect(writeZipBytes([]));
      expect(emptyZip.length, 22);
      expect(emptyZip[0], 0x50);
      expect(sha256Hex(emptyZip), sha256Hex(collect(writeZipBytes(const []))));
      expect(ZipDecoder().decodeBytes(emptyZip, verify: true).files, isEmpty);
    });

    test('chunk boundaries never change the archive bytes', () {
      final reference = collect(writeZipBytes(buildEntries()));
      final referenceDigest = sha256Hex(reference);
      for (final chunkSize in [
        1,
        2,
        3,
        7,
        64,
        257,
        1024,
        4096,
        65536,
        100000,
      ]) {
        final chunks = writeZipBytes(
          buildEntries(),
          chunkSize: chunkSize,
        ).toList();
        expect(chunks, isNotEmpty, reason: 'chunkSize=$chunkSize');
        for (var i = 0; i < chunks.length; i++) {
          expect(
            chunks[i],
            isNotEmpty,
            reason: 'no empty chunks, chunkSize=$chunkSize index=$i',
          );
          if (i < chunks.length - 1) {
            expect(
              chunks[i].length,
              chunkSize,
              reason:
                  'non-final chunks are full, chunkSize=$chunkSize index=$i',
            );
          } else {
            expect(
              chunks[i].length,
              inInclusiveRange(1, chunkSize),
              reason: 'final chunk length, chunkSize=$chunkSize',
            );
          }
        }
        final bytes = collect(chunks);
        expect(
          sha256Hex(bytes),
          referenceDigest,
          reason: 'chunkSize=$chunkSize must not affect archive bytes',
        );
        expect(bytes, reference, reason: 'chunkSize=$chunkSize');
      }
    });

    test('default chunk size is 65536 and chunks are owned copies', () {
      final chunks = writeZipBytes(buildEntries()).toList();
      expect(chunks.length, greaterThan(1));
      for (var i = 0; i < chunks.length - 1; i++) {
        expect(chunks[i].length, 65536);
      }
      // Retaining everything while draining still round-trips: yielded
      // buffers are not reused/overwritten by later chunks.
      final archive = ZipDecoder().decodeBytes(collect(chunks), verify: true);
      expect(
        List<int>.from(archive.findFile('binary/data.bin')!.content),
        _noise,
      );
    });

    test('streams compressed output before the entry content ends', () {
      const totalSlices = 128;
      const sliceSize = 4096;
      final payload = noiseBytes(totalSlices * sliceSize, 0x5EED);
      var produced = 0;
      Iterable<List<int>> content() sync* {
        for (var i = 0; i < totalSlices; i++) {
          produced++;
          yield Uint8List.sublistView(
            payload,
            i * sliceSize,
            (i + 1) * sliceSize,
          );
        }
      }

      final iterator = writeZipBytes([
        ZipEntry('big.bin', content()),
      ], chunkSize: 512).iterator;
      expect(iterator.moveNext(), isTrue);
      expect(iterator.current.length, 512);
      final producedAtFirstChunk = produced;
      // The archive has to start before the whole 512 KiB entry is consumed.
      expect(
        producedAtFirstChunk,
        lessThan(totalSlices ~/ 2),
        reason:
            'first output chunk arrived after $producedAtFirstChunk of '
            '$totalSlices input slices (${producedAtFirstChunk * sliceSize} bytes)',
      );
      expect(producedAtFirstChunk, greaterThan(0));

      // Continue lazily: while chunks keep coming, more content gets consumed.
      final collected = <List<int>>[iterator.current];
      var chunksSeen = 1;
      while (iterator.moveNext()) {
        collected.add(iterator.current);
        chunksSeen++;
      }
      expect(produced, totalSlices, reason: 'full drain consumes all slices');

      final bytes = collect(collected);
      final archive = ZipDecoder().decodeBytes(bytes, verify: true);
      expect(List<int>.from(archive.findFile('big.bin')!.content), payload);
      // The 512 KiB incompressible payload needs many 512-byte output chunks.
      expect(chunksSeen, greaterThan(100));
    });

    test('rejects a non-positive chunk size eagerly', () {
      for (final chunkSize in [0, -1, -65536]) {
        expect(
          () => writeZipBytes(buildEntries(), chunkSize: chunkSize),
          throwsA(isA<DocumentWriteException>()),
          reason: 'chunkSize=$chunkSize',
        );
      }
    });

    test('rejects unsafe, empty and duplicate entry names', () {
      const unsafeNames = [
        '',
        '/absolute.txt',
        'trailing/',
        '../escape.txt',
        'word/../../escape.txt',
        'word/./file.xml',
        'a//b.txt',
        r'word\document.xml',
        'C:/Windows/evil.txt',
        'c:evil.txt',
      ];
      for (final name in unsafeNames) {
        expect(
          () => writeZipBytes([ZipEntry(name, const [])]).toList(),
          throwsA(isA<DocumentWriteException>()),
          reason: 'unsafe name ${jsonEncode(name)}',
        );
      }
      expect(
        () => writeZipBytes([
          ZipEntry('word/document.xml', const []),
          ZipEntry('Word/Document.xml', const []),
        ]).toList(),
        throwsA(isA<DocumentWriteException>()),
        reason:
            'case-insensitive duplicate names are rejected like the reference package check',
      );
      expect(
        () => writeZipBytes([
          ZipEntry('a.txt', const []),
          ZipEntry('a.txt', const []),
        ]).toList(),
        throwsA(isA<DocumentWriteException>()),
      );
      // Sanity: ordinary relative paths with spaces/Unicode are accepted.
      final bytes = collect(
        writeZipBytes([ZipEntry('中文/说明 1.txt', chunked(utf8.encode('ok'), 1))]),
      );
      expect(
        ZipDecoder().decodeBytes(bytes, verify: true).files.single.name,
        '中文/说明 1.txt',
      );
    });

    test('rejects entry names with unpaired surrogates', () {
      for (final name in [
        'bad\uD800.txt',
        'bad\uDC00.txt',
        'bad\uD800\uD800.txt',
      ]) {
        expect(
          () => writeZipBytes([ZipEntry(name, const [])]).toList(),
          throwsA(isA<DocumentWriteException>()),
          reason: 'name=${name.codeUnits}',
        );
      }
    });

    test('rejects archives with more than 65535 entries eagerly', () {
      final entries = List<ZipEntry>.generate(
        65536,
        (i) => ZipEntry('f$i.txt', const []),
      );
      expect(
        () => writeZipBytes(entries),
        throwsA(isA<DocumentWriteException>()),
      );
    });

    test('entry content is pulled lazily and only once', () {
      const totalSlices = 40;
      const sliceSize = 4096;
      final payload = noiseBytes(totalSlices * sliceSize, 0x0BADF00D);
      var pulls = 0;
      Iterable<List<int>> content() sync* {
        for (var i = 0; i < totalSlices; i++) {
          pulls++;
          yield Uint8List.sublistView(
            payload,
            i * sliceSize,
            (i + 1) * sliceSize,
          );
        }
      }

      final iterable = writeZipBytes([
        ZipEntry('lazy.bin', content()),
      ], chunkSize: 256);
      expect(pulls, 0, reason: 'nothing is consumed before iteration starts');
      final iterator = iterable.iterator;
      expect(iterator.moveNext(), isTrue);
      final pullsAtFirstChunk = pulls;
      expect(pullsAtFirstChunk, greaterThan(0));
      expect(
        pullsAtFirstChunk,
        lessThan(totalSlices),
        reason:
            'first 256-byte chunk arrives after $pullsAtFirstChunk of '
            '$totalSlices content slices',
      );
      while (iterator.moveNext()) {}
      expect(
        pulls,
        totalSlices,
        reason: 'each content part is pulled exactly once',
      );
    });
  });
}
