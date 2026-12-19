part of '../read.dart';

// ---------------------------------------------------------------------------
// Minimal safe ZIP reader (G-19)
//
// The reader works on the raw central-directory entry names, never on a
// normalised path. Metadata (entry count, names, encryption, ZIP64, declared
// sizes, total size, compression ratio) is validated before any payload is
// decompressed; payloads are decompressed in bounded chunks and checked
// against both the declared size and the CRC-32.
// ---------------------------------------------------------------------------

const int _zipLocalSignature = 0x04034b50;
const int _zipCentralSignature = 0x02014b50;
const int _zipEndSignature = 0x06054b50;
const int _zip64EndLocatorSignature = 0x07064b50;
const int _zipFlagEncrypted = 0x0001;
const int _zipFlagStrongEncryption = 0x0040;
const int _zipFlagUtf8 = 0x0800;
const int _zipMethodStored = 0;
const int _zipMethodDeflate = 8;
const int _zipAesExtraId = 0x9901;
const int _zipZip64ExtraId = 0x0001;
const int _zip32Max = 0xFFFFFFFF;
const int _zip16Max = 0xFFFF;

int _u16(Uint8List bytes, int offset) =>
    bytes[offset] | (bytes[offset + 1] << 8);

int _u32(Uint8List bytes, int offset) =>
    bytes[offset] |
    (bytes[offset + 1] << 8) |
    (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24);

bool _isAsciiLetter(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

final class _ZipEntry {
  _ZipEntry({
    required this.name,
    required this.flags,
    required this.method,
    required this.crc,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
    required this.dataOffset,
    required this.isDirectory,
  });

  final String name;
  final int flags;
  final int method;
  final int crc;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
  final int dataOffset;
  final bool isDirectory;
}

final class _ZipPackage {
  _ZipPackage._(this._bytes, this.entries)
      : byName = {
          for (final entry in entries)
            if (!entry.isDirectory) entry.name: entry,
        };

  final Uint8List _bytes;
  final List<_ZipEntry> entries;

  /// File entries keyed by their exact archive name.
  final Map<String, _ZipEntry> byName;

  static _ZipPackage parse(Uint8List bytes, _ReadContext context) {
    final limits = context.limits;
    if (bytes.length < 22) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP结构无效：长度不足22字节，找不到中央目录结束记录',
      );
    }
    context.checkTime();

    // Locate the end-of-central-directory record. A candidate only counts if
    // its comment length ends exactly at end of file (no trailing garbage).
    var eocd = -1;
    final lowest = bytes.length - 22 - 0xFFFF;
    final first = lowest < 0 ? 0 : lowest;
    for (var pos = bytes.length - 22; pos >= first; pos--) {
      if (_u32(bytes, pos) == _zipEndSignature) {
        final commentLength = _u16(bytes, pos + 20);
        if (pos + 22 + commentLength == bytes.length) {
          eocd = pos;
          break;
        }
      }
    }
    if (eocd < 0) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP结构无效：找不到中央目录结束记录（损坏或被截断）',
      );
    }

    final diskNumber = _u16(bytes, eocd + 4);
    final centralDisk = _u16(bytes, eocd + 6);
    final entriesOnDisk = _u16(bytes, eocd + 8);
    final totalEntries = _u16(bytes, eocd + 10);
    final centralSize = _u32(bytes, eocd + 12);
    final centralOffset = _u32(bytes, eocd + 16);

    // ZIP64: any sentinel or a ZIP64 end-of-central-directory locator.
    final hasZip64Locator =
        eocd >= 20 && _u32(bytes, eocd - 20) == _zip64EndLocatorSignature;
    if (hasZip64Locator ||
        diskNumber == _zip16Max ||
        centralDisk == _zip16Max ||
        entriesOnDisk == _zip16Max ||
        totalEntries == _zip16Max ||
        centralSize == _zip32Max ||
        centralOffset == _zip32Max) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP64格式不受支持（受控拒绝）',
      );
    }
    if (diskNumber != 0 || centralDisk != 0 || entriesOnDisk != totalEntries) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        '不支持分卷/多磁盘ZIP',
      );
    }
    if (totalEntries > limits.maxEntries) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'ZIP条目数 $totalEntries 超出上限 ${limits.maxEntries}',
      );
    }

    final centralStart = centralOffset;
    final centralEnd = centralOffset + centralSize;
    if (centralStart > centralEnd || centralEnd != eocd) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP中央目录位置或长度与结束记录不一致',
      );
    }

    final entries = <_ZipEntry>[];
    final seenNames = <String>{};
    final seenLocalOffsets = <int>{};
    var totalUncompressed = 0;
    var pos = centralStart;
    for (var index = 0; index < totalEntries; index++) {
      context.checkTime();
      if (pos + 46 > centralEnd || _u32(bytes, pos) != _zipCentralSignature) {
        throw const DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP中央目录记录损坏或条目数不一致',
        );
      }
      final flags = _u16(bytes, pos + 8);
      final method = _u16(bytes, pos + 10);
      final crc = _u32(bytes, pos + 16);
      final compressedSize = _u32(bytes, pos + 20);
      final uncompressedSize = _u32(bytes, pos + 24);
      final nameLength = _u16(bytes, pos + 28);
      final extraLength = _u16(bytes, pos + 30);
      final commentLength = _u16(bytes, pos + 32);
      final localOffset = _u32(bytes, pos + 42);
      final recordEnd = pos + 46 + nameLength + extraLength + commentLength;
      if (recordEnd > centralEnd) {
        throw const DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP中央目录记录越界',
        );
      }

      if ((flags & _zipFlagEncrypted) != 0 ||
          (flags & _zipFlagStrongEncryption) != 0 ||
          method == 99) {
        throw const DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP包含加密条目，不受支持',
        );
      }
      if (uncompressedSize == _zip32Max ||
          compressedSize == _zip32Max ||
          localOffset == _zip32Max) {
        throw const DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP64条目不受支持（受控拒绝）',
        );
      }
      if (method != _zipMethodStored && method != _zipMethodDeflate) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP压缩方法 $method 不受支持（仅支持存储与DEFLATE）',
        );
      }

      final nameStart = pos + 46;
      final extraStart = nameStart + nameLength;
      final extraEnd = extraStart + extraLength;
      _scanZipExtra(bytes, extraStart, extraEnd, 'central directory');

      final rawName = Uint8List.sublistView(bytes, nameStart, extraStart);
      final name = _decodeZipEntryName(rawName, flags);
      final isDirectory = _validateZipEntryName(name);
      final duplicateKey = name.toLowerCase();
      if (!seenNames.add(duplicateKey)) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP包含重复条目名：$name',
        );
      }
      if (isDirectory) {
        if (uncompressedSize != 0 || compressedSize != 0) {
          throw DocumentReadException(
            DocumentReadCategory.zip,
            'ZIP目录条目包含数据：$name',
          );
        }
      }
      if (uncompressedSize > limits.maxEntryUncompressedBytes) {
        throw DocumentReadException(
          DocumentReadCategory.budget,
          'ZIP单条解压大小 $uncompressedSize 超出上限 '
          '${limits.maxEntryUncompressedBytes}：$name',
        );
      }
      totalUncompressed += uncompressedSize;

      if (!seenLocalOffsets.add(localOffset)) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP多个条目共享同一本地文件头：$name',
        );
      }
      final dataOffset = _validateLocalHeader(
        bytes,
        localOffset,
        centralStart,
        name: name,
        rawName: rawName,
        method: method,
      );
      if (dataOffset + compressedSize > centralStart) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP条目数据越过中央目录起点：$name',
        );
      }

      entries.add(
        _ZipEntry(
          name: name,
          flags: flags,
          method: method,
          crc: crc,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localHeaderOffset: localOffset,
          dataOffset: dataOffset,
          isDirectory: isDirectory,
        ),
      );
      pos = recordEnd;
    }
    if (pos != centralEnd) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP中央目录长度与条目数不一致',
      );
    }

    if (totalUncompressed > limits.maxTotalUncompressedBytes) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'ZIP总解压大小 $totalUncompressed 超出上限 '
        '${limits.maxTotalUncompressedBytes}',
      );
    }
    if (totalUncompressed > limits.minCompressionRatioTotalBytes &&
        totalUncompressed > limits.maxCompressionRatio * bytes.length) {
      final ratio = totalUncompressed / bytes.length;
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'ZIP压缩比异常：总解压大小 $totalUncompressed / 输入 ${bytes.length} '
        '= ${ratio.toStringAsFixed(1)} 倍，超过 ${limits.maxCompressionRatio} 倍'
        '（解压总量阈值 ${limits.minCompressionRatioTotalBytes} 字节）',
      );
    }
    return _ZipPackage._(bytes, entries);
  }

  /// Extracts one non-directory entry, verifying its actual size and CRC-32.
  Uint8List extract(_ZipEntry entry, _ReadContext context) {
    context.checkTime();
    final start = entry.dataOffset;
    final end = start + entry.compressedSize;
    if (end > _bytes.length) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目数据越界：${entry.name}',
      );
    }
    if (entry.method == _zipMethodStored) {
      if (entry.compressedSize != entry.uncompressedSize) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP存储条目大小不一致：${entry.name}',
        );
      }
      final output = Uint8List.sublistView(_bytes, start, end);
      if (_crc32(output) != entry.crc) {
        throw DocumentReadException(
          DocumentReadCategory.zip,
          'ZIP条目CRC校验失败：${entry.name}',
        );
      }
      return output;
    }

    // DEFLATE: inflate in bounded chunks so a lying size declaration cannot
    // make us allocate an unbounded buffer.
    final builder = BytesBuilder();
    final sink = _LimitedInflateSink(
      builder: builder,
      entryName: entry.name,
      entryLimit: context.limits.maxEntryUncompressedBytes,
      declaredSize: entry.uncompressedSize,
    );
    final decoder = ZLibDecoder(raw: true).startChunkedConversion(sink);
    try {
      const chunk = 64 * 1024;
      for (var offset = start; offset < end; offset += chunk) {
        context.checkTime();
        final chunkEnd = offset + chunk < end ? offset + chunk : end;
        decoder.add(Uint8List.sublistView(_bytes, offset, chunkEnd));
      }
      decoder.close();
    } on DocumentReadException {
      rethrow;
    } catch (_) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目DEFLATE数据损坏：${entry.name}',
      );
    }
    final output = builder.takeBytes();
    if (output.length != entry.uncompressedSize) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目实际解压大小 ${output.length} 与目录声明 '
        '${entry.uncompressedSize} 不一致：${entry.name}',
      );
    }
    if (_crc32(output) != entry.crc) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目CRC校验失败：${entry.name}',
      );
    }
    return output;
  }
}

final class _LimitedInflateSink implements Sink<List<int>> {
  _LimitedInflateSink({
    required this.builder,
    required this.entryName,
    required this.entryLimit,
    required this.declaredSize,
  });

  final BytesBuilder builder;
  final String entryName;
  final int entryLimit;
  final int declaredSize;
  int _total = 0;

  @override
  void add(List<int> data) {
    if (data.isEmpty) return;
    _total += data.length;
    if (_total > entryLimit) {
      throw DocumentReadException(
        DocumentReadCategory.budget,
        'ZIP条目实际解压大小超过单条上限 $entryLimit：$entryName',
      );
    }
    if (_total > declaredSize) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目实际解压大小超过中央目录声明 $declaredSize：$entryName',
      );
    }
    builder.add(data);
  }

  @override
  void close() {}
}

void _scanZipExtra(
  Uint8List bytes,
  int start,
  int end,
  String where,
) {
  var pos = start;
  while (pos < end) {
    if (pos + 4 > end) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP扩展字段截断（$where）',
      );
    }
    final id = _u16(bytes, pos);
    final size = _u16(bytes, pos + 2);
    if (id == _zipZip64ExtraId) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP64扩展字段不受支持（受控拒绝）',
      );
    }
    if (id == _zipAesExtraId) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP AES加密条目不受支持',
      );
    }
    if (pos + 4 + size > end) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP扩展字段长度越界（$where）',
      );
    }
    pos += 4 + size;
  }
}

String _decodeZipEntryName(Uint8List rawName, int flags) {
  final isUtf8 = (flags & _zipFlagUtf8) != 0;
  if (isUtf8) {
    try {
      return utf8.decode(rawName);
    } catch (_) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目名不是有效的UTF-8',
      );
    }
  }
  for (final byte in rawName) {
    if (byte >= 0x80) {
      throw const DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目名未设置UTF-8标志且包含非ASCII字节，编码不受支持',
      );
    }
  }
  return String.fromCharCodes(rawName);
}

/// Validates the raw entry name and returns true for a directory entry
/// (trailing `/`).
///
/// Policy (stricter than the JS reference, see reader.md G-19): leading `/`,
/// any backslash (including UNC), a drive prefix, empty segments, `.` and
/// `..` segments are all rejected. Directory entries are allowed but ignored.
bool _validateZipEntryName(String name) {
  if (name.isEmpty) {
    throw const DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP条目名为空',
    );
  }
  for (final unit in name.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目名包含控制字符：${_printable(name)}',
      );
    }
  }
  if (name.startsWith('/')) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP包含绝对路径条目：$name',
    );
  }
  if (name.contains('\\')) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP条目名包含反斜杠（含UNC路径）：$name',
    );
  }
  if (name.length >= 2 &&
      name.codeUnitAt(1) == 0x3A &&
      _isAsciiLetter(name.codeUnitAt(0))) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP条目名包含盘符：$name',
    );
  }
  final isDirectory = name.endsWith('/');
  final body =
      isDirectory ? name.substring(0, name.length - 1) : name;
  if (body.isEmpty) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP条目名无效：$name',
    );
  }
  for (final segment in body.split('/')) {
    if (segment.isEmpty) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目名包含空路径段：$name',
      );
    }
    if (segment == '.' || segment == '..') {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP条目名包含不安全路径段（. 或 ..）：$name',
      );
    }
  }
  return isDirectory;
}

/// Validates the local file header referenced by a central directory record
/// and returns the offset of the compressed payload.
int _validateLocalHeader(
  Uint8List bytes,
  int localOffset,
  int centralStart, {
  required String name,
  required Uint8List rawName,
  required int method,
}) {
  if (localOffset + 30 > centralStart || localOffset < 0) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP本地文件头越界：$name',
    );
  }
  if (_u32(bytes, localOffset) != _zipLocalSignature) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP本地文件头签名无效：$name',
    );
  }
  final localFlags = _u16(bytes, localOffset + 6);
  final localMethod = _u16(bytes, localOffset + 8);
  if ((localFlags & _zipFlagEncrypted) != 0 ||
      (localFlags & _zipFlagStrongEncryption) != 0) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP包含加密条目，不受支持：$name',
    );
  }
  if (localMethod != method) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP本地文件头压缩方法与中央目录不一致：$name',
    );
  }
  final nameLength = _u16(bytes, localOffset + 26);
  final extraLength = _u16(bytes, localOffset + 28);
  final nameStart = localOffset + 30;
  final extraStart = nameStart + nameLength;
  final dataOffset = extraStart + extraLength;
  if (dataOffset > centralStart) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP本地文件头越界：$name',
    );
  }
  final localName = Uint8List.sublistView(bytes, nameStart, extraStart);
  if (localName.length != rawName.length) {
    throw DocumentReadException(
      DocumentReadCategory.zip,
      'ZIP本地文件名与中央目录不一致：$name',
    );
  }
  for (var i = 0; i < rawName.length; i++) {
    if (localName[i] != rawName[i]) {
      throw DocumentReadException(
        DocumentReadCategory.zip,
        'ZIP本地文件名与中央目录不一致：$name',
      );
    }
  }
  _scanZipExtra(bytes, extraStart, dataOffset, 'local header');
  return dataOffset;
}

String _printable(String value) {
  final out = StringBuffer();
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) {
      out.write('\\x${unit.toRadixString(16).padLeft(2, '0')}');
    } else {
      out.writeCharCode(unit);
    }
  }
  return out.toString();
}

// CRC-32 (IEEE 802.3, polynomial 0xEDB88320), as required by ZIP.
final Uint32List _readCrcTable = _buildReadCrcTable();

Uint32List _buildReadCrcTable() {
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

int _crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (var i = 0; i < data.length; i++) {
    c = _readCrcTable[(c ^ data[i]) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
