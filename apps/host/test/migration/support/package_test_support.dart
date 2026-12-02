/// Shared test helpers for the host migration package tests.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_host/src/migration/package_crypto.dart';
import 'package:jingyu_host/src/migration/package_header.dart';

/// Fixed fake passphrase used by every migration test. Never a real secret.
const List<int> testPassphrase = [
  0x74, 0x65, 0x73, 0x74, // test
  0x2d, 0x70, 0x61, 0x73, 0x73, 0x70, 0x68, 0x72, 0x61, 0x73, 0x65, //
];

/// Cheap deterministic KDF for framing tests.
///
/// Production packages always use [Pbkdf2PackageKdf]; this only keeps the
/// container/framing tests fast and is injected explicitly.
final class FastPackageKdf implements PackageKdf {
  const FastPackageKdf();

  @override
  Uint8List derive(List<int> passphrase, Uint8List salt, int iterations) {
    final digest = crypto.sha256.convert([
      ...passphrase,
      0x00,
      ...salt,
      0x00,
      ...utf8.encode('iterations=$iterations'),
    ]);
    return Uint8List.fromList(digest.bytes);
  }
}

const PackageKdf testKdf = FastPackageKdf();

PackageHeader testHeader({
  required PackageKeyMaterial material,
  String? packageId,
  String createdAt = '2026-12-03T00:00:00.000Z',
  Map<String, int> tableCounts = const {
    'account': 1,
    'device': 1,
    'messages': 2,
    'attachments': 0,
    'key_store': 1,
  },
}) => PackageHeader(
  version: packageFormatVersion,
  createdAt: createdAt,
  packageId: packageId ?? base64Encode(packageRandomBytes(packageIdLength)),
  source: const PackageSourceInfo(
    platform: 'test',
    hostVersion: '0.1.0',
    dataDirName: 'host-data',
  ),
  database: PackageDatabaseInfo(
    userVersion: 0,
    integrityCheck: 'ok',
    schemaVersion: 3,
    migrationCount: 3,
    tableCounts: tableCounts,
  ),
  kdf: PackageKdfInfo(
    name: packageKdfName,
    iterations: material.iterations,
    salt: material.salt,
    verifier: material.verifier,
  ),
  cipher: const PackageCipherInfo(
    name: packageCipherName,
    chunkSize: packageChunkSize,
  ),
);

Uint8List u32(int value) {
  final data = ByteData(4)..setUint32(0, value);
  return data.buffer.asUint8List();
}

Uint8List u64(int value) {
  final data = ByteData(8)..setUint64(0, value);
  return data.buffer.asUint8List();
}

int readU32(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getUint32(offset);

void writeU32(Uint8List bytes, int offset, int value) =>
    ByteData.sublistView(bytes).setUint32(offset, value);

/// One member written by [writeRawPackage]; path/hash may be intentionally
/// malicious to test reader-side validation.
final class RawMember {
  const RawMember(
    this.path,
    this.bytes, {
    this.sha256Override,
    this.mode = '0600',
  });

  final String path;
  final List<int> bytes;
  final String? sha256Override;
  final String mode;
}

/// Writes a syntactically valid package without writer-side validation.
///
/// Used only to forge hostile packages for reader rejection tests.
Future<void> writeRawPackage({
  required String packagePath,
  required PackageHeader header,
  required PackageKeyMaterial material,
  required List<RawMember> members,
  String? manifestJsonOverride,
  Uint8List? headerBytesOverride,
}) async {
  final headerBytes = headerBytesOverride ?? header.encode();
  final manifest =
      manifestJsonOverride ??
      jsonEncode({
        'format': 'jingyu-host-package-manifest',
        'version': packageFormatVersion,
        'createdAt': header.createdAt,
        'packageId': header.packageId,
        'headerSha256': sha256Hex(headerBytes),
        'members': [
          for (final member in members)
            {
              'path': member.path,
              'size': member.bytes.length,
              'sha256': member.sha256Override ?? sha256Hex(member.bytes),
              'mode': member.mode,
            },
        ],
      });

  final plaintext = BytesBuilder(copy: false);
  void frame(String name, List<int> content) {
    final nameBytes = utf8.encode(name);
    plaintext
      ..add(u32(nameBytes.length))
      ..add(nameBytes)
      ..add(u64(content.length))
      ..add(content);
  }

  frame('manifest.json', utf8.encode(manifest));
  for (final member in members) {
    frame(member.path, member.bytes);
  }
  final stream = plaintext.takeBytes();

  final handle = await File(packagePath).open(mode: FileMode.writeOnly);
  final cipher = PackageChunkCipher(
    packageId: header.packageId,
    key: material.key,
  );
  try {
    await handle.writeFrom(utf8.encode(packageMagic));
    await handle.writeFrom(u32(headerBytes.length));
    await handle.writeFrom(headerBytes);
    for (var index = 0, offset = 0; offset < stream.length; index++) {
      final end = min(offset + packageChunkSize, stream.length);
      final chunk = Uint8List.sublistView(stream, offset, end);
      final sealed = cipher.seal(index, chunk);
      await handle.writeFrom(
        Uint8List.fromList([...u32(sealed.length + 4), ...u32(index)]),
      );
      await handle.writeFrom(sealed);
      offset = end;
    }
    await handle.flush();
  } finally {
    await handle.close();
    cipher.dispose();
  }
}

/// Locates the first payload chunk record after magic+header.
int firstChunkOffset(Uint8List fileBytes) {
  final magicLength = utf8.encode(packageMagic).length;
  final headerLength = readU32(fileBytes, magicLength);
  return magicLength + 4 + headerLength;
}
