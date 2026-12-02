/// `JYHOSTPKG1` encrypted migration package: writer and reader.
///
/// On-disk layout (all integers big-endian):
///
/// ```text
/// magic "JYHOSTPKG1\n"
/// u32 headerLength
/// header JSON (UTF-8, plaintext; exactly headerLength bytes)
/// repeated chunk records:
///   u32 recordLength      // bytes after this field: 4 + 12 + ct + 16
///   u32 chunkIndex
///   12-byte nonce
///   ciphertext || 16-byte GCM tag
/// ```
///
/// The decrypted chunk sequence is the plaintext member stream:
///
/// ```text
/// repeated members:
///   u32 nameLength
///   name (UTF-8, validated relative path)
///   u64 contentSize
///   content bytes
/// ```
///
/// The first member is always `manifest.json` (see [PackageManifest]); the
/// manifest binds the plaintext header through `headerSha256` and every payload
/// member through size + SHA-256 + mode.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'member_paths.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';
import 'package_header.dart';

/// A member to write into the package payload.
sealed class PackageMemberSource {
  const PackageMemberSource({required this.path, required this.mode});

  final String path;
  final String mode;

  int get size;
}

final class BytesPackageMember extends PackageMemberSource {
  BytesPackageMember({
    required super.path,
    required List<int> bytes,
    super.mode = '0600',
  }) : bytes = Uint8List.fromList(bytes);

  final Uint8List bytes;

  @override
  int get size => bytes.length;

  /// Erases the in-memory copy (used for the raw `kek.bin` member).
  void destroy() => bytes.fillRange(0, bytes.length, 0);
}

final class FilePackageMember extends PackageMemberSource {
  const FilePackageMember({
    required super.path,
    required this.file,
    required this.size,
    super.mode = '0600',
  });

  final File file;

  @override
  final int size;
}

final class PackageWriteResult {
  const PackageWriteResult({
    required this.packagePath,
    required this.packageSha256,
    required this.sidecarPath,
    required this.memberCount,
    required this.payloadBytes,
    required this.headerSha256,
  });

  final String packagePath;
  final String packageSha256;
  final String? sidecarPath;
  final int memberCount;
  final int payloadBytes;
  final String headerSha256;
}

/// Writes a package atomically: the final file only appears after every member
/// has been hashed and fully written.
Future<PackageWriteResult> writeMigrationPackage({
  required String outputPath,
  required PackageHeader header,
  required PackageKeyMaterial keyMaterial,
  required List<PackageMemberSource> members,
  bool writeSidecar = true,
}) async {
  if (outputPath.isEmpty) {
    throw const MigrationException.io('output_path_invalid', '输出路径为空');
  }
  if (await File(outputPath).exists()) {
    throw const MigrationException.usage('output_exists', '输出文件已存在，拒绝覆盖');
  }
  final parent = Directory(File(outputPath).parent.path);
  if (!await parent.exists()) {
    throw const MigrationException.io('output_parent_missing', '输出目录不存在');
  }
  if (keyMaterial.verifier != header.kdf.verifier ||
      keyMaterial.iterations != header.kdf.iterations ||
      !constantTimeEquals(keyMaterial.salt, header.kdf.salt)) {
    throw const MigrationException.io(
      'key_material_mismatch',
      '内部错误：口令派生参数与包头不一致',
    );
  }
  if (members.length > packageMaxMembers) {
    throw const MigrationException.usage('members_too_many', '成员数量超出上限');
  }

  final seen = <String>{};
  for (final member in members) {
    final validated = _validateWriterPath(member.path);
    if (!seen.add(validated)) {
      throw const MigrationException.usage('member_duplicate', '存在重复成员路径');
    }
    if (member.size < 0 || member.size > packageMaxMemberBytes) {
      throw const MigrationException.usage('member_size_invalid', '成员大小非法');
    }
  }

  final headerBytes = header.encode();
  if (headerBytes.length > packageMaxHeaderBytes) {
    throw const MigrationException.io('header_too_large', '包头超出大小上限');
  }

  // Hash every member before the payload is written: manifest.json is the first
  // decrypted member and must already contain the final digests.
  final manifestMembers = <PackageManifestMember>[];
  for (final member in members) {
    final digest = switch (member) {
      BytesPackageMember(:final bytes) => sha256Hex(bytes),
      FilePackageMember(:final file, :final size) => await _hashFileMember(
        file,
        size,
      ),
    };
    manifestMembers.add(
      PackageManifestMember(
        path: member.path,
        size: member.size,
        sha256: digest,
        mode: member.mode,
      ),
    );
  }
  final manifest = PackageManifest(
    createdAt: header.createdAt,
    packageId: header.packageId,
    headerSha256: sha256Hex(headerBytes),
    members: manifestMembers,
  );
  final manifestBytes = manifest.encode();
  if (manifestBytes.length > packageMaxManifestBytes) {
    throw const MigrationException.usage('manifest_too_large', '清单超出大小上限');
  }

  final tempPath =
      '$outputPath.tmp-$pid-${base64Url.encode(packageRandomBytes(6))}';
  final tempFile = File(tempPath);
  RandomAccessFile? handle;
  var published = false;
  try {
    handle = await tempFile.open(mode: FileMode.writeOnly);
    await handle.writeFrom(utf8.encode(packageMagic));
    final lengthBytes = ByteData(4)..setUint32(0, headerBytes.length);
    await handle.writeFrom(lengthBytes.buffer.asUint8List());
    await handle.writeFrom(headerBytes);

    final chunkCipher = PackageChunkCipher(
      packageId: header.packageId,
      key: keyMaterial.key,
    );
    try {
      final sink = _ChunkedPackageWriter(handle, chunkCipher);
      await _writeMemberFrameHeader(
        sink,
        'manifest.json',
        manifestBytes.length,
      );
      await sink.add(manifestBytes);
      for (final member in members) {
        await _writeMemberFrameHeader(sink, member.path, member.size);
        switch (member) {
          case BytesPackageMember(:final bytes):
            await sink.add(bytes);
          case FilePackageMember(:final file, :final size):
            var written = 0;
            await for (final chunk in file.openRead()) {
              written += chunk.length;
              if (written > size) {
                throw const MigrationException.io(
                  'member_size_changed',
                  '成员在导出过程中发生变化',
                );
              }
              await sink.add(chunk);
            }
            if (written != size) {
              throw const MigrationException.io(
                'member_size_changed',
                '成员在导出过程中发生变化',
              );
            }
        }
      }
      await sink.close();
    } finally {
      chunkCipher.dispose();
    }
    await handle.flush();
    await handle.close();
    handle = null;
    final packageSha256 = await sha256FileHex(tempPath);
    await tempFile.rename(outputPath);
    published = true;

    String? sidecarPath;
    if (writeSidecar) {
      sidecarPath = '$outputPath.sha256';
      final sidecarTemp = File('$sidecarPath.tmp-$pid-$packageSha256');
      final baseName = outputPath.split(RegExp(r'[\\/]')).last;
      await sidecarTemp.writeAsString(
        '$packageSha256  $baseName\n',
        flush: true,
      );
      await sidecarTemp.rename(sidecarPath);
    }
    return PackageWriteResult(
      packagePath: outputPath,
      packageSha256: packageSha256,
      sidecarPath: sidecarPath,
      memberCount: members.length,
      payloadBytes: members.fold(0, (sum, member) => sum + member.size),
      headerSha256: sha256Hex(headerBytes),
    );
  } catch (_) {
    try {
      await handle?.close();
    } catch (_) {}
    handle = null;
    if (!published) {
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
    rethrow;
  }
}

String _validateWriterPath(String path) {
  try {
    return validatePackageMemberPath(path);
  } on MigrationException {
    throw const MigrationException.usage(
      'member_path_invalid',
      '待导出文件路径不适合作为包成员（fail-closed）',
    );
  }
}

Future<String> _hashFileMember(File file, int expectedSize) async {
  var size = 0;
  final accumulator = Sha256Accumulator();
  await for (final chunk in file.openRead()) {
    size += chunk.length;
    if (size > expectedSize) {
      throw const MigrationException.io('member_size_changed', '成员在导出过程中发生变化');
    }
    accumulator.add(chunk);
  }
  if (size != expectedSize) {
    throw const MigrationException.io('member_size_changed', '成员在导出过程中发生变化');
  }
  return accumulator.closeHex();
}

/// Writes the plaintext member frame prefix `[u32 nameLen][name][u64 size]`.
Future<void> _writeMemberFrameHeader(
  _ChunkedPackageWriter sink,
  String name,
  int size,
) async {
  final nameBytes = utf8.encode(name);
  final builder = BytesBuilder(copy: false)
    ..add(_uint32Bytes(nameBytes.length))
    ..add(nameBytes)
    ..add(_uint64Bytes(size));
  await sink.add(builder.takeBytes());
}

Uint8List _uint32Bytes(int value) {
  final data = ByteData(4)..setUint32(0, value);
  return data.buffer.asUint8List();
}

Uint8List _uint64Bytes(int value) {
  final data = ByteData(8)..setUint64(0, value);
  return data.buffer.asUint8List();
}

final class _ChunkedPackageWriter {
  _ChunkedPackageWriter(this._file, this._cipher)
    : _buffer = Uint8List(packageChunkSize);

  final RandomAccessFile _file;
  final PackageChunkCipher _cipher;
  final Uint8List _buffer;
  int _filled = 0;
  int _index = 0;

  Future<void> add(List<int> data) async {
    var offset = 0;
    while (offset < data.length) {
      final take = min(packageChunkSize - _filled, data.length - offset);
      _buffer.setRange(_filled, _filled + take, data, offset);
      _filled += take;
      offset += take;
      if (_filled == packageChunkSize) await _flush();
    }
  }

  Future<void> close() async {
    if (_filled > 0) await _flush();
  }

  Future<void> _flush() async {
    final plaintext = Uint8List.sublistView(_buffer, 0, _filled);
    final sealed = _cipher.seal(_index, plaintext);
    final recordHeader = ByteData(8)
      ..setUint32(0, sealed.length + 4)
      ..setUint32(4, _index);
    await _file.writeFrom(recordHeader.buffer.asUint8List());
    await _file.writeFrom(sealed);
    _filled = 0;
    _index++;
  }
}

/// Sequential reader for one package file.
final class PackageReader {
  PackageReader._({
    required this.packagePath,
    required this.packageFileSize,
    required this.header,
    required this.headerBytes,
    required RandomAccessFile file,
    required PackageChunkCipher cipher,
    required _PlaintextCursor cursor,
  }) : _file = file,
       _cipher = cipher,
       _cursor = cursor;

  final String packagePath;
  final int packageFileSize;
  final PackageHeader header;
  final Uint8List headerBytes;
  final RandomAccessFile _file;
  final PackageChunkCipher _cipher;
  final _PlaintextCursor _cursor;
  PackageManifest? _manifest;
  bool _closed = false;

  /// Opens [packagePath] and returns a reader positioned at the member stream.
  ///
  /// A wrong passphrase fails with [MigrationFailureKind.passphrase] (exit 2);
  /// malformed files fail with [MigrationFailureKind.corrupted] (exit 3).
  static Future<PackageReader> open(
    String packagePath, {
    required List<int> passphrase,
    PackageKdf packageKdf = const Pbkdf2PackageKdf(),
  }) async {
    final file = File(packagePath);
    if (!await file.exists()) {
      throw const MigrationException.usage('package_missing', '迁移包文件不存在');
    }
    final handle = await file.open(mode: FileMode.read);
    var accepted = false;
    try {
      final fileSize = await handle.length();
      final magicBytes = utf8.encode(packageMagic);
      if (fileSize < magicBytes.length + 4) {
        throw const MigrationException.corrupted(
          'package_truncated',
          '迁移包文件过短',
        );
      }
      final magic = await handle.read(magicBytes.length);
      if (!_bytesEqual(magic, magicBytes)) {
        throw const MigrationException.corrupted(
          'package_magic_invalid',
          '不是 JYHOSTPKG1 迁移包（magic 不匹配）',
        );
      }
      final lengthBytes = await handle.read(4);
      if (lengthBytes.length != 4) {
        throw const MigrationException.corrupted(
          'package_truncated',
          '迁移包包头长度缺失',
        );
      }
      final headerLength = ByteData.sublistView(lengthBytes).getUint32(0);
      if (headerLength == 0 || headerLength > packageMaxHeaderBytes) {
        throw const MigrationException.corrupted('header_invalid', '迁移包包头长度非法');
      }
      final headerBytes = await handle.read(headerLength);
      if (headerBytes.length != headerLength) {
        throw const MigrationException.corrupted(
          'package_truncated',
          '迁移包包头不完整',
        );
      }
      final header = PackageHeader.decode(headerBytes);
      final cipher = _openChunkCipher(header, passphrase, packageKdf);
      final cursor = _PlaintextCursor(handle, cipher);
      final reader = PackageReader._(
        packagePath: packagePath,
        packageFileSize: fileSize,
        header: header,
        headerBytes: headerBytes,
        file: handle,
        cipher: cipher,
        cursor: cursor,
      );
      accepted = true;
      return reader;
    } finally {
      if (!accepted) {
        await handle.close();
      }
    }
  }

  /// Derives the package key and verifies the header key-check value.
  ///
  /// The verifier distinguishes a wrong passphrase from corrupted ciphertext
  /// without exposing the passphrase itself.
  static PackageChunkCipher _openChunkCipher(
    PackageHeader header,
    List<int> passphrase,
    PackageKdf packageKdf,
  ) {
    final material = header.deriveKey(passphrase, packageKdf: packageKdf);
    try {
      final expected = base64Decode(header.kdf.verifier);
      final actual = base64Decode(material.verifier);
      if (!constantTimeEquals(expected, actual)) {
        throw const MigrationException.passphrase(
          'wrong_passphrase',
          '口令错误（或包头 KDF 参数被篡改），无法解密迁移包',
        );
      }
      return PackageChunkCipher(packageId: header.packageId, key: material.key);
    } finally {
      material.destroy();
    }
  }

  /// Reads and authenticates `manifest.json`, the first member in the stream.
  Future<PackageManifest> readManifest() async {
    final cached = _manifest;
    if (cached != null) return cached;
    final frame = await _readMemberFrame();
    if (frame.path != 'manifest.json') {
      throw const MigrationException.corrupted(
        'manifest_missing',
        '迁移包首个成员不是 manifest.json',
      );
    }
    if (frame.size > packageMaxManifestBytes) {
      throw const MigrationException.corrupted(
        'manifest_too_large',
        '迁移包清单超出大小上限',
      );
    }
    final bytes = await _cursor.readExact(frame.size);
    final manifest = PackageManifest.decode(bytes);
    if (!constantTimeEquals(
      utf8.encode(manifest.headerSha256),
      utf8.encode(sha256Hex(headerBytes)),
    )) {
      throw const MigrationException.corrupted(
        'header_tampered',
        '包头与清单摘要不匹配（包头被篡改）',
      );
    }
    if (manifest.packageId != header.packageId) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单与包头的 packageId 不一致',
      );
    }
    _manifest = manifest;
    return manifest;
  }

  /// Walks payload members in manifest order, verifying path/size/SHA-256.
  Future<void> forEachPayloadMember(
    FutureOr<void> Function(PackagePayloadMember member) action,
  ) async {
    final manifest = await readManifest();
    for (final expected in manifest.members) {
      final frame = await _readMemberFrame();
      if (frame.path != expected.path) {
        throw const MigrationException.corrupted(
          'member_order_mismatch',
          '包成员顺序与清单不一致',
        );
      }
      if (frame.size != expected.size) {
        throw const MigrationException.corrupted(
          'member_size_mismatch',
          '包成员大小与清单不一致',
        );
      }
      final content = _MemberContent(_cursor, expected);
      final member = PackagePayloadMember._(expected, content);
      await action(member);
      await content.finish();
    }
    if (await _cursor.hasMore()) {
      throw const MigrationException.corrupted(
        'package_trailing_data',
        '迁移包尾部存在清单之外的加密数据',
      );
    }
  }

  /// Reads all members into memory; only for tests and small packages.
  Future<Map<String, Uint8List>> readAllMembers() async {
    final result = <String, Uint8List>{};
    await forEachPayloadMember((member) async {
      result[member.path] = await member.readAll();
    });
    return result;
  }

  Future<({String path, int size})> _readMemberFrame() async {
    final nameLengthBytes = await _cursor.readExact(4);
    final nameLength = ByteData.sublistView(nameLengthBytes).getUint32(0);
    if (nameLength == 0 || nameLength > packageMaxMemberPathChars * 4) {
      throw const MigrationException.corrupted(
        'member_frame_invalid',
        '包成员名长度非法',
      );
    }
    final nameBytes = await _cursor.readExact(nameLength);
    final String name;
    try {
      name = utf8.decode(nameBytes);
    } on FormatException {
      throw const MigrationException.corrupted(
        'member_frame_invalid',
        '包成员名不是合法 UTF-8',
      );
    }
    validatePackageMemberPath(name);
    final sizeBytes = await _cursor.readExact(8);
    final size = ByteData.sublistView(sizeBytes).getUint64(0);
    if (size > packageMaxMemberBytes) {
      throw const MigrationException.corrupted(
        'member_frame_invalid',
        '包成员大小超出上限',
      );
    }
    return (path: name, size: size);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _cipher.dispose();
    await _file.close();
  }
}

/// One payload member of an open package. Consume it exactly once.
final class PackagePayloadMember {
  PackagePayloadMember._(this.member, this._content);

  final PackageManifestMember member;
  final _MemberContent _content;

  String get path => member.path;
  int get size => member.size;
  String get mode => member.mode;

  Future<Uint8List> readAll() async {
    final builder = BytesBuilder(copy: true);
    await forEachChunk(builder.add);
    return builder.takeBytes();
  }

  Future<void> forEachChunk(
    FutureOr<void> Function(Uint8List chunk) action,
  ) async {
    while (true) {
      final chunk = await _content.readChunk(packageChunkSize);
      if (chunk == null) return;
      await action(chunk);
    }
  }

  Future<void> writeTo(File file) async {
    final parent = file.parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    final handle = await file.open(mode: FileMode.writeOnly);
    try {
      await forEachChunk((chunk) async {
        await handle.writeFrom(chunk);
      });
      await handle.flush();
    } finally {
      await handle.close();
    }
  }
}

final class _MemberContent {
  _MemberContent(this._cursor, this._member) : _remaining = _member.size;

  final _PlaintextCursor _cursor;
  final PackageManifestMember _member;
  final Sha256Accumulator _digest = Sha256Accumulator();
  int _remaining;
  bool _finished = false;

  Future<Uint8List?> readChunk(int max) async {
    if (_finished) return null;
    if (_remaining == 0) return null;
    final data = await _cursor.take(min(max, _remaining));
    if (data == null) {
      throw const MigrationException.corrupted(
        'member_truncated',
        '包成员数据不完整（包被截断）',
      );
    }
    _remaining -= data.length;
    _digest.add(data);
    return data;
  }

  Future<void> finish() async {
    if (_finished) return;
    while (await readChunk(packageChunkSize) != null) {}
    _finished = true;
    final actual = _digest.closeHex();
    if (actual != _member.sha256) {
      throw const MigrationException.corrupted(
        'member_hash_mismatch',
        '包成员 SHA-256 与清单不匹配（包被篡改）',
      );
    }
  }
}

final class _PlaintextCursor {
  _PlaintextCursor(this._file, this._cipher);

  final RandomAccessFile _file;
  final PackageChunkCipher _cipher;
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;
  int _chunkIndex = 0;
  bool _eof = false;
  bool _finished = false;

  static final Uint8List _empty = Uint8List(0);

  Future<Uint8List?> take(int max) async {
    if (max <= 0) return _empty;
    if (_offset >= _buffer.length) {
      if (_eof || !await _loadNextChunk()) return null;
    }
    final available = _buffer.length - _offset;
    final count = available < max ? available : max;
    final result = Uint8List.fromList(
      Uint8List.sublistView(_buffer, _offset, _offset + count),
    );
    _offset += count;
    return result;
  }

  Future<Uint8List> readExact(int count) async {
    final builder = BytesBuilder(copy: true);
    var remaining = count;
    while (remaining > 0) {
      final chunk = await take(remaining);
      if (chunk == null) {
        throw const MigrationException.corrupted(
          'package_truncated',
          '迁移包数据不完整（包被截断）',
        );
      }
      builder.add(chunk);
      remaining -= chunk.length;
    }
    return builder.takeBytes();
  }

  Future<bool> hasMore() async {
    if (_offset < _buffer.length) return true;
    if (_eof) return false;
    return _loadNextChunk();
  }

  Future<bool> _loadNextChunk() async {
    if (_finished || _eof) return false;
    final lengthBytes = await _file.read(4);
    if (lengthBytes.isEmpty) {
      _eof = true;
      _finished = true;
      return false;
    }
    if (lengthBytes.length != 4) {
      throw const MigrationException.corrupted(
        'package_truncated',
        '加密分块记录头不完整（包被截断）',
      );
    }
    final recordLength = ByteData.sublistView(lengthBytes).getUint32(0);
    if (recordLength < 4 + packageNonceLength + packageTagLength ||
        recordLength > packageChunkSize + 32) {
      throw const MigrationException.corrupted(
        'chunk_length_invalid',
        '加密分块长度非法',
      );
    }
    final indexBytes = await _file.read(4);
    if (indexBytes.length != 4) {
      throw const MigrationException.corrupted(
        'package_truncated',
        '加密分块索引不完整（包被截断）',
      );
    }
    final index = ByteData.sublistView(indexBytes).getUint32(0);
    if (index != _chunkIndex) {
      throw MigrationException.corrupted(
        'chunk_index_mismatch',
        '加密分块序号错乱（期望 $_chunkIndex，实际 $index）',
      );
    }
    final payload = await _file.read(recordLength - 4);
    if (payload.length != recordLength - 4) {
      throw const MigrationException.corrupted(
        'package_truncated',
        '加密分块数据不完整（包被截断）',
      );
    }
    _buffer = _cipher.open(_chunkIndex, payload);
    _offset = 0;
    _chunkIndex++;
    return true;
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
