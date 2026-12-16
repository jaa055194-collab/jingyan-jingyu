/// Deterministic streaming ZIP writer used by the three OOXML writers.
///
/// Design notes:
/// * Content is compressed incrementally with `dart:io`'s raw DEFLATE
///   (`ZLibEncoder(raw: true)`, level 6). Neither the entry content nor the
///   archive is ever materialised in memory; only the fixed-size output
///   chunk buffer and the central-directory records (bounded by the entry
///   count) are kept.
/// * Because sizes and CRC are not known before streaming an entry, local
///   headers use the general-purpose bit 3 "data descriptor" form: CRC and
///   sizes are zero in the local header and follow the compressed data in a
///   16-byte data descriptor (with signature). The central directory carries
///   the real CRC and sizes, which is what standard readers use.
/// * Timestamps are fixed at 1980-01-01 00:00:00 (DOS time 0, date 0x0021),
///   entry order is the caller's order, names are UTF-8 (general-purpose bit
///   11), there are no extra fields, no comments and no directory entries.
///   The same entries therefore always produce identical bytes.
///
/// ZIP64 is intentionally not implemented: entries whose uncompressed or
/// compressed size, or the archive offset, would exceed 32 bits, and archives
/// with more than 65535 entries, raise [DocumentWriteException] instead of
/// silently producing a corrupt archive.
library;

import 'dart:collection';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

import 'errors.dart';
import 'writers/byte_utils.dart';

/// One file to store in a ZIP archive.
///
/// [content] is iterated exactly once, lazily, while the archive is consumed.
/// It may yield any number of byte lists of any size; they are sliced into
/// bounded pieces internally.
final class ZipEntry {
  ZipEntry(this.name, this.content, {this.compress = true});

  /// Archive path using forward slashes, for example `word/document.xml`.
  final String name;

  /// Lazy content stream. The iterable is never rewound or cached.
  final Iterable<List<int>> content;

  /// Whether to use DEFLATE (method 8). When false the entry is stored
  /// uncompressed (method 0).
  final bool compress;
}

/// Default archive timestamp: 1980-01-01 00:00:00 (the DOS epoch).
const int kZipDosTime = 0;
const int kZipDosDate = 0x0021;

const int _localHeaderSignature = 0x04034b50;
const int _centralHeaderSignature = 0x02014b50;
const int _endOfCentralDirectorySignature = 0x06054b50;
const int _dataDescriptorSignature = 0x08074b50;

const int _versionNeeded = 20; // 2.0: deflate + data descriptors
const int _versionMadeBy = 0x0014; // 2.0, MS-DOS attribute host
const int _utf8NameFlag = 0x0800;
const int _dataDescriptorFlag = 0x0008;
const int _methodStored = 0;
const int _methodDeflate = 8;
const int _maxUint32 = 0xFFFFFFFF;
const int _maxUint16 = 0xFFFF;
const int _deflateLevel = 6;

/// Returns a lazy stream of the complete ZIP archive for [entries].
///
/// Chunks have exactly [chunkSize] bytes except the final chunk, which has
/// 1..[chunkSize] bytes. Cancelling iteration at any chunk boundary leaves a
/// partially written archive; no cleanup is needed because nothing is stored.
///
/// Throws [DocumentWriteException] eagerly for a non-positive [chunkSize] or
/// too many entries, and during iteration for invalid/duplicate names,
/// XML-unrelated Unicode errors in names, ZIP 32-bit limits and compressor
/// failures.
Iterable<List<int>> writeZipBytes(
  List<ZipEntry> entries, {
  int chunkSize = kDefaultChunkSize,
}) {
  checkChunkSize(chunkSize);
  if (entries.length > _maxUint16) {
    throw const DocumentWriteException(
      'ZIP archive has more than 65535 entries',
    );
  }
  return rechunk(_zipParts(entries), chunkSize);
}

final class _CentralRecord {
  const _CentralRecord({
    required this.nameBytes,
    required this.flags,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });

  final Uint8List nameBytes;
  final int flags;
  final int method;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;

  Uint8List toBytes() {
    final bytes = Uint8List(46 + nameBytes.length);
    final data = ByteData.sublistView(bytes);
    data.setUint32(0, _centralHeaderSignature, Endian.little);
    data.setUint16(4, _versionMadeBy, Endian.little);
    data.setUint16(6, _versionNeeded, Endian.little);
    data.setUint16(8, flags, Endian.little);
    data.setUint16(10, method, Endian.little);
    data.setUint16(12, kZipDosTime, Endian.little);
    data.setUint16(14, kZipDosDate, Endian.little);
    data.setUint32(16, crc, Endian.little);
    data.setUint32(20, compressedSize, Endian.little);
    data.setUint32(24, uncompressedSize, Endian.little);
    data.setUint16(28, nameBytes.length, Endian.little);
    data.setUint16(30, 0, Endian.little); // extra field length
    data.setUint16(32, 0, Endian.little); // file comment length
    data.setUint16(34, 0, Endian.little); // disk number start
    data.setUint16(36, 0, Endian.little); // internal file attributes
    data.setUint32(38, 0, Endian.little); // external file attributes
    data.setUint32(42, localHeaderOffset, Endian.little);
    bytes.setRange(46, 46 + nameBytes.length, nameBytes);
    return bytes;
  }
}

final class _CollectingSink implements Sink<List<int>> {
  _CollectingSink(this._queue);

  final Queue<List<int>> _queue;

  @override
  void add(List<int> data) {
    // zlib's output buffers are owned by the native filter until the next
    // call; copy so a chunk that is yielded (or still queued) stays valid.
    if (data.isNotEmpty) _queue.add(Uint8List.fromList(data));
  }

  @override
  void close() {}
}

Iterable<List<int>> _zipParts(List<ZipEntry> entries) sync* {
  final records = <_CentralRecord>[];
  final seenNames = <String>{};
  var offset = 0;

  for (final entry in entries) {
    final name = entry.name;
    _validateEntryName(name);
    final nameBytes = utf8Strict(name, 'ZIP条目名称');
    if (nameBytes.length > _maxUint16) {
      throw const DocumentWriteException('ZIP entry name is too long');
    }
    final duplicateKey = name.toLowerCase();
    if (!seenNames.add(duplicateKey)) {
      throw DocumentWriteException(
        'ZIP archive contains a duplicate entry: $name',
      );
    }

    final method = entry.compress ? _methodDeflate : _methodStored;
    final flags = _utf8NameFlag | _dataDescriptorFlag;
    final localHeaderOffset = offset;
    final localHeader = _localHeader(
      nameBytes: nameBytes,
      method: method,
      flags: flags,
    );
    offset += localHeader.length;
    yield localHeader;

    var crc = 0;
    var uncompressedSize = 0;
    var compressedSize = 0;

    if (method == _methodDeflate) {
      final queue = Queue<List<int>>();
      final encoder = ZLibEncoder(
        raw: true,
        level: _deflateLevel,
      ).startChunkedConversion(_CollectingSink(queue));
      for (final part in entry.content) {
        for (final slice in sliceBytes(part, kContentSliceSize)) {
          crc = crc32Update(crc, slice);
          uncompressedSize += slice.length;
          if (uncompressedSize > _maxUint32) {
            throw const DocumentWriteException(
              'ZIP entry is too large for the 32-bit archive format',
            );
          }
          encoder.add(slice);
          while (queue.isNotEmpty) {
            final out = queue.removeFirst();
            compressedSize += out.length;
            if (compressedSize > _maxUint32) {
              throw const DocumentWriteException(
                'ZIP entry is too large for the 32-bit archive format',
              );
            }
            offset += out.length;
            if (offset > _maxUint32) {
              throw const DocumentWriteException(
                'ZIP archive is too large for the 32-bit format',
              );
            }
            yield out;
          }
        }
      }
      encoder.close();
      while (queue.isNotEmpty) {
        final out = queue.removeFirst();
        compressedSize += out.length;
        if (compressedSize > _maxUint32) {
          throw const DocumentWriteException(
            'ZIP entry is too large for the 32-bit archive format',
          );
        }
        offset += out.length;
        if (offset > _maxUint32) {
          throw const DocumentWriteException(
            'ZIP archive is too large for the 32-bit format',
          );
        }
        yield out;
      }
    } else {
      for (final part in entry.content) {
        for (final slice in sliceBytes(part, kContentSliceSize)) {
          crc = crc32Update(crc, slice);
          uncompressedSize += slice.length;
          compressedSize += slice.length;
          if (uncompressedSize > _maxUint32) {
            throw const DocumentWriteException(
              'ZIP entry is too large for the 32-bit archive format',
            );
          }
          offset += slice.length;
          if (offset > _maxUint32) {
            throw const DocumentWriteException(
              'ZIP archive is too large for the 32-bit archive format',
            );
          }
          yield slice;
        }
      }
    }

    final descriptor = _dataDescriptor(
      crc: crc,
      compressedSize: compressedSize,
      uncompressedSize: uncompressedSize,
    );
    offset += descriptor.length;
    if (offset > _maxUint32) {
      throw const DocumentWriteException(
        'ZIP archive is too large for the 32-bit format',
      );
    }
    yield descriptor;

    records.add(
      _CentralRecord(
        nameBytes: nameBytes,
        flags: flags,
        method: method,
        crc: crc,
        compressedSize: compressedSize,
        uncompressedSize: uncompressedSize,
        localHeaderOffset: localHeaderOffset,
      ),
    );
  }

  final centralDirectoryOffset = offset;
  var centralDirectorySize = 0;
  for (final record in records) {
    final bytes = record.toBytes();
    centralDirectorySize += bytes.length;
    offset += bytes.length;
    yield bytes;
  }
  final end = _endOfCentralDirectory(
    entryCount: records.length,
    centralDirectorySize: centralDirectorySize,
    centralDirectoryOffset: centralDirectoryOffset,
  );
  offset += end.length;
  yield end;
}

/// Rejects names that could escape the extraction directory or that are not
/// plain forward-slash file paths. All archive names produced by the writers
/// are static ASCII paths; this is defence in depth for direct callers.
void _validateEntryName(String name) {
  if (name.isEmpty) {
    throw const DocumentWriteException('ZIP entry name must not be empty');
  }
  if (name.startsWith('/') || name.endsWith('/')) {
    throw DocumentWriteException(
      'ZIP entry name is not a relative file path: $name',
    );
  }
  if (name.contains('\\')) {
    throw DocumentWriteException(
      'ZIP entry name must use forward slashes: $name',
    );
  }
  if (name.length >= 2 && name.codeUnitAt(1) == 0x3A) {
    // "C:..." drive-qualified name.
    final first = name.codeUnitAt(0);
    if ((first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A)) {
      throw DocumentWriteException(
        'ZIP entry name must not contain a drive: $name',
      );
    }
  }
  for (final segment in name.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw DocumentWriteException(
        'ZIP entry name contains an unsafe segment: $name',
      );
    }
  }
}

Uint8List _localHeader({
  required Uint8List nameBytes,
  required int method,
  required int flags,
}) {
  final bytes = Uint8List(30 + nameBytes.length);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, _localHeaderSignature, Endian.little);
  data.setUint16(4, _versionNeeded, Endian.little);
  data.setUint16(6, flags, Endian.little);
  data.setUint16(8, method, Endian.little);
  data.setUint16(10, kZipDosTime, Endian.little);
  data.setUint16(12, kZipDosDate, Endian.little);
  // CRC and sizes are unknown while streaming; bit 3 signals the trailing
  // data descriptor that carries them.
  data.setUint32(14, 0, Endian.little);
  data.setUint32(18, 0, Endian.little);
  data.setUint32(22, 0, Endian.little);
  data.setUint16(26, nameBytes.length, Endian.little);
  data.setUint16(28, 0, Endian.little); // no extra field
  bytes.setRange(30, 30 + nameBytes.length, nameBytes);
  return bytes;
}

Uint8List _dataDescriptor({
  required int crc,
  required int compressedSize,
  required int uncompressedSize,
}) {
  final bytes = Uint8List(16);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, _dataDescriptorSignature, Endian.little);
  data.setUint32(4, crc, Endian.little);
  data.setUint32(8, compressedSize, Endian.little);
  data.setUint32(12, uncompressedSize, Endian.little);
  return bytes;
}

Uint8List _endOfCentralDirectory({
  required int entryCount,
  required int centralDirectorySize,
  required int centralDirectoryOffset,
}) {
  final bytes = Uint8List(22);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, _endOfCentralDirectorySignature, Endian.little);
  data.setUint16(4, 0, Endian.little); // number of this disk
  data.setUint16(6, 0, Endian.little); // disk with central directory
  data.setUint16(8, entryCount, Endian.little);
  data.setUint16(10, entryCount, Endian.little);
  data.setUint32(12, centralDirectorySize, Endian.little);
  data.setUint32(16, centralDirectoryOffset, Endian.little);
  data.setUint16(20, 0, Endian.little); // archive comment length
  return bytes;
}

// ---------------------------------------------------------------------------
// CRC-32 (IEEE 802.3, polynomial 0xEDB88320), as required by ZIP.
// ---------------------------------------------------------------------------

final Uint32List _crc32Table = _buildCrc32Table();

Uint32List _buildCrc32Table() {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  return table;
}

/// Computes the CRC-32 of [data] in one pass.
int crc32(List<int> data) => crc32Update(0, data);

/// Continues a CRC-32 computation: pass the previous result (or 0 to start)
/// and the next bytes; returns the updated CRC. Lets the ZIP writer checksum
/// streamed content slice by slice without buffering it.
int crc32Update(int crc, List<int> data) {
  var c = (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  for (var i = 0; i < data.length; i++) {
    c = _crc32Table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
