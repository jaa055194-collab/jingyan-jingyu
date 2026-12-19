/// Minimal raw ZIP builder used to craft security test samples and attack
/// fixtures. It is a reference/test helper only and is not exported by the
/// package; the production readers never use it.
///
/// It writes classic 32-bit ZIP records with full control over entry names,
/// compression method, flags, declared sizes/CRC and extra fields, which is
/// exactly what the malicious-sample generator and the ZIP tests need.
library;

import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

/// One entry for [buildZipBytes].
class ZipSpec {
  ZipSpec(
    this.name,
    this.data, {
    this.compress = true,
    this.encrypt = false,
    this.methodOverride,
    this.declaredUncompressedSize,
    this.declaredCrc,
    this.zip64Extra = false,
    this.zip64ExtraInLocal = false,
  });

  /// Raw archive name. Attack samples intentionally pass unsafe names here.
  final String name;

  /// Payload bytes (uncompressed).
  final List<int> data;

  /// Compress with raw DEFLATE (method 8) when true, store (method 0) otherwise.
  final bool compress;

  /// Sets general-purpose bit 0 (encrypted); the payload is still plaintext.
  final bool encrypt;

  /// Overrides the method field (for example 12 to probe unsupported methods).
  final int? methodOverride;

  /// Lies about the uncompressed size in the central directory.
  final int? declaredUncompressedSize;

  /// Overrides the CRC recorded in local + central directories.
  final int? declaredCrc;

  /// Adds a ZIP64 (0x0001) extra field to the central directory record.
  final bool zip64Extra;

  /// Adds a ZIP64 (0x0001) extra field to the local file header.
  final bool zip64ExtraInLocal;
}

/// Builds a classic ZIP archive from [entries] in order.
///
/// [zip64Eocd] writes the ZIP64 sentinel values (0xFFFF entry count and
/// 0xFFFFFFFF central directory offset/size) into the end-of-central-directory
/// record. [declaredEntryCount] overrides the entry count written in the EOCD
/// (used to probe mismatches).
Uint8List buildZipBytes(
  List<ZipSpec> entries, {
  bool zip64Eocd = false,
  int? declaredEntryCount,
}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  final localOffsets = <int>[];
  for (final entry in entries) {
    localOffsets.add(out.length);
    final nameBytes = _utf8(entry.name);
    final dataBytes = Uint8List.fromList(entry.data);
    final crc = entry.declaredCrc ?? crc32(dataBytes);
    final method = entry.methodOverride ?? (entry.compress ? 8 : 0);
    final compressed = method == 8
        ? Uint8List.fromList(ZLibEncoder(raw: true, level: 6).convert(dataBytes))
        : dataBytes;
    final declaredUncompressed =
        entry.declaredUncompressedSize ?? dataBytes.length;
    var flags = 0x0800; // UTF-8 file name
    if (entry.encrypt) flags |= 0x0001;

    final localExtra = entry.zip64ExtraInLocal
        ? _zip64Extra(declaredUncompressed)
        : Uint8List(0);
    final localHeader = _localHeader(
      flags: flags,
      method: method,
      crc: crc,
      compressedSize: compressed.length,
      uncompressedSize: declaredUncompressed,
      nameBytes: nameBytes,
      extra: localExtra,
    );
    out.add(localHeader);
    out.add(compressed);

    final centralExtra =
        entry.zip64Extra ? _zip64Extra(declaredUncompressed) : Uint8List(0);
    final centralRecord = _centralHeader(
      flags: flags,
      method: method,
      crc: crc,
      compressedSize: compressed.length,
      uncompressedSize: declaredUncompressed,
      nameBytes: nameBytes,
      extra: centralExtra,
      localHeaderOffset: localOffsets.last,
    );
    central.add(centralRecord);
  }
  final centralOffset = out.length;
  final centralBytes = central.takeBytes();
  out.add(centralBytes);
  final count = declaredEntryCount ?? entries.length;
  out.add(
    _eocd(
      entryCount: zip64Eocd ? 0xFFFF : count,
      centralSize: zip64Eocd ? 0xFFFFFFFF : centralBytes.length,
      centralOffset: zip64Eocd ? 0xFFFFFFFF : centralOffset,
    ),
  );
  return out.takeBytes();
}

Uint8List _utf8(String value) => Uint8List.fromList(utf8.encode(value));

Uint8List _zip64Extra(int uncompressedSize) {
  final bytes = Uint8List(4 + 8);
  final data = ByteData.sublistView(bytes);
  data.setUint16(0, 0x0001, Endian.little);
  data.setUint16(2, 8, Endian.little);
  data.setUint32(4, uncompressedSize & 0xFFFFFFFF, Endian.little);
  data.setUint32(8, (uncompressedSize >> 32) & 0xFFFFFFFF, Endian.little);
  return bytes;
}

Uint8List _localHeader({
  required int flags,
  required int method,
  required int crc,
  required int compressedSize,
  required int uncompressedSize,
  required Uint8List nameBytes,
  required Uint8List extra,
}) {
  final bytes = Uint8List(30 + nameBytes.length + extra.length);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x04034b50, Endian.little);
  data.setUint16(4, 20, Endian.little);
  data.setUint16(6, flags, Endian.little);
  data.setUint16(8, method, Endian.little);
  data.setUint16(10, 0, Endian.little);
  data.setUint16(12, 0x0021, Endian.little);
  data.setUint32(14, crc, Endian.little);
  data.setUint32(18, compressedSize, Endian.little);
  data.setUint32(22, uncompressedSize, Endian.little);
  data.setUint16(26, nameBytes.length, Endian.little);
  data.setUint16(28, extra.length, Endian.little);
  bytes.setRange(30, 30 + nameBytes.length, nameBytes);
  bytes.setRange(
    30 + nameBytes.length,
    30 + nameBytes.length + extra.length,
    extra,
  );
  return bytes;
}

Uint8List _centralHeader({
  required int flags,
  required int method,
  required int crc,
  required int compressedSize,
  required int uncompressedSize,
  required Uint8List nameBytes,
  required Uint8List extra,
  required int localHeaderOffset,
}) {
  final bytes = Uint8List(46 + nameBytes.length + extra.length);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x02014b50, Endian.little);
  data.setUint16(4, 20, Endian.little);
  data.setUint16(6, 20, Endian.little);
  data.setUint16(8, flags, Endian.little);
  data.setUint16(10, method, Endian.little);
  data.setUint16(12, 0, Endian.little);
  data.setUint16(14, 0x0021, Endian.little);
  data.setUint32(16, crc, Endian.little);
  data.setUint32(20, compressedSize, Endian.little);
  data.setUint32(24, uncompressedSize, Endian.little);
  data.setUint16(28, nameBytes.length, Endian.little);
  data.setUint16(30, extra.length, Endian.little);
  data.setUint16(32, 0, Endian.little);
  data.setUint16(34, 0, Endian.little);
  data.setUint16(36, 0, Endian.little);
  data.setUint32(38, 0, Endian.little);
  data.setUint32(42, localHeaderOffset, Endian.little);
  bytes.setRange(46, 46 + nameBytes.length, nameBytes);
  bytes.setRange(
    46 + nameBytes.length,
    46 + nameBytes.length + extra.length,
    extra,
  );
  return bytes;
}

Uint8List _eocd({
  required int entryCount,
  required int centralSize,
  required int centralOffset,
}) {
  final bytes = Uint8List(22);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 0x06054b50, Endian.little);
  data.setUint16(4, 0, Endian.little);
  data.setUint16(6, 0, Endian.little);
  data.setUint16(8, entryCount & 0xFFFF, Endian.little);
  data.setUint16(10, entryCount & 0xFFFF, Endian.little);
  data.setUint32(12, centralSize, Endian.little);
  data.setUint32(16, centralOffset, Endian.little);
  data.setUint16(20, 0, Endian.little);
  return bytes;
}

final Uint32List _crcTable = _buildCrcTable();

Uint32List _buildCrcTable() {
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

/// CRC-32 (IEEE 802.3, polynomial 0xEDB88320).
int crc32(List<int> data) {
  var c = 0xFFFFFFFF;
  for (var i = 0; i < data.length; i++) {
    c = _crcTable[(c ^ data[i]) & 0xFF] ^ (c >> 8);
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
