@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/migration/member_paths.dart';
import 'package:jingyu_host/src/migration/migration_errors.dart';
import 'package:jingyu_host/src/migration/package_crypto.dart';
import 'package:jingyu_host/src/migration/package_format.dart';
import 'package:jingyu_host/src/migration/package_header.dart';
import 'package:test/test.dart';

import 'support/package_test_support.dart';

void main() {
  late Directory dir;
  late PackageKeyMaterial material;
  late PackageHeader header;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-pkg-');
    material = preparePackageKey(testPassphrase, kdf: testKdf);
    header = testHeader(material: material);
  });

  tearDown(() async {
    material.destroy();
    await dir.delete(recursive: true);
  });

  Future<PackageWriteResult> writeSamplePackage({
    String name = 'sample.jyhostpkg',
    List<PackageMemberSource>? members,
  }) async {
    final file = File('${dir.path}/blob.bin');
    // A few KiB is enough for framing/tamper tests; the round-trip test below
    // covers multi-chunk payloads explicitly.
    final small = Uint8List.fromList(
      List<int>.generate(4096, (index) => index % 251),
    );
    await file.writeAsBytes(small, flush: true);
    return writeMigrationPackage(
      outputPath: '${dir.path}/$name',
      header: header,
      keyMaterial: material,
      members:
          members ??
          [
            BytesPackageMember(
              path: 'small.txt',
              bytes: utf8.encode('hello migration'),
              mode: '0644',
            ),
            FilePackageMember(
              path: 'media/owner/blob.bin',
              file: file,
              size: small.length,
              mode: '0644',
            ),
          ],
    );
  }

  test('round-trip preserves members, header and chunked framing', () async {
    final big = Uint8List.fromList(
      List<int>.generate(packageChunkSize + 123, (index) => index % 251),
    );
    final file = File('${dir.path}/blob.bin');
    await file.writeAsBytes(big, flush: true);
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final result = await writeMigrationPackage(
      outputPath: packagePath,
      header: header,
      keyMaterial: material,
      members: [
        BytesPackageMember(
          path: 'small.txt',
          bytes: utf8.encode('hello migration'),
          mode: '0644',
        ),
        FilePackageMember(
          path: 'media/owner/blob.bin',
          file: file,
          size: big.length,
          mode: '0644',
        ),
      ],
    );

    expect(result.memberCount, 2);
    expect(result.payloadBytes, big.length + 'hello migration'.length);
    // Default v1 header must advertise the mandated 600000 iterations.
    expect(header.kdf.iterations, 600000);
    expect(header.cipher.chunkSize, 1024 * 1024);
    expect(await sha256FileHex(packagePath), result.packageSha256);
    final sidecar = File('$packagePath.sha256');
    expect(await sidecar.exists(), isTrue);
    final sidecarText = (await sidecar.readAsString()).trim();
    expect(sidecarText.split(RegExp(r'\s+')).first, result.packageSha256);
    final bytes = await File(packagePath).readAsBytes();
    expect(
      bytes.sublist(0, utf8.encode(packageMagic).length),
      utf8.encode(packageMagic),
    );
    // The payload exceeds one 1 MiB plaintext chunk.
    expect(bytes.length, greaterThan(packageChunkSize));

    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      expect(reader.header.packageId, header.packageId);
      expect(reader.header.source.platform, 'test');
      expect(reader.header.database.integrityCheck, 'ok');
      final manifest = await reader.readManifest();
      expect(manifest.members.map((member) => member.path), [
        'small.txt',
        'media/owner/blob.bin',
      ]);
      expect(manifest.members.first.mode, '0644');
      expect(manifest.members.last.sha256, sha256Hex(big));
      final collected = <String, Uint8List>{};
      await reader.forEachPayloadMember((member) async {
        collected[member.path] = await member.readAll();
      });
      expect(utf8.decode(collected['small.txt']!), 'hello migration');
      expect(collected['media/owner/blob.bin'], big);
    } finally {
      await reader.close();
    }
  });

  test('real PBKDF2-HMAC-SHA256 matches the reference vector', () {
    // Generated with python hashlib.pbkdf2_hmac('sha256', ...).
    final key = derivePackageKey(
      utf8.encode('migration-test-passphrase'),
      utf8.encode('0123456789abcdef'),
      iterations: 1000,
    );
    expect(
      key.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
      'b92911931a226770a55e19027253581ec7cdcde0ee76df66f6f6e7a056c65bd9',
    );
  });

  test(
    'real default KDF round-trips with the minimum accepted iterations',
    () async {
      final realMaterial = preparePackageKey(
        testPassphrase,
        iterations: packageMinKdfIterations,
      );
      final realHeader = testHeader(material: realMaterial);
      final packagePath = '${dir.path}/real-kdf.jyhostpkg';
      try {
        await writeMigrationPackage(
          outputPath: packagePath,
          header: realHeader,
          keyMaterial: realMaterial,
          members: [
            BytesPackageMember(path: 'host.env', bytes: utf8.encode('K=V')),
          ],
        );
        final reader = await PackageReader.open(
          packagePath,
          passphrase: testPassphrase,
        );
        try {
          await reader.readManifest();
          final members = await reader.readAllMembers();
          expect(utf8.decode(members['host.env']!), 'K=V');
        } finally {
          await reader.close();
        }
        expect(realHeader.kdf.iterations, packageMinKdfIterations);
      } finally {
        realMaterial.destroy();
      }
    },
  );

  test('wrong passphrase fails with the passphrase exit class', () async {
    await writeSamplePackage();
    await expectLater(
      () => PackageReader.open(
        '${dir.path}/sample.jyhostpkg',
        passphrase: utf8.encode('wrong-fixed-fake-passphrase'),
        packageKdf: testKdf,
      ),
      throwsA(
        isA<MigrationException>()
            .having(
              (error) => error.kind,
              'kind',
              MigrationFailureKind.passphrase,
            )
            .having((error) => error.exitCode, 'exitCode', 2),
      ),
    );
  });

  test('tampered header is detected through the manifest digest', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    final headerLength = readU32(bytes, utf8.encode(packageMagic).length);
    final headerStart = utf8.encode(packageMagic).length + 4;
    final headerText = utf8.decode(
      bytes.sublist(headerStart, headerStart + headerLength),
    );
    final tampered = headerText.replaceFirst(
      '"integrityCheck":"ok"',
      '"integrityCheck":"no"',
    );
    expect(tampered.length, headerText.length);
    bytes.setRange(
      headerStart,
      headerStart + headerLength,
      utf8.encode(tampered),
    );
    await File(packagePath).writeAsBytes(bytes, flush: true);

    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await expectLater(
        reader.readManifest(),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.code,
            'code',
            'header_tampered',
          ),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('tampered salt is reported as a wrong passphrase', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    final headerLength = readU32(bytes, utf8.encode(packageMagic).length);
    final headerStart = utf8.encode(packageMagic).length + 4;
    final headerText = utf8.decode(
      bytes.sublist(headerStart, headerStart + headerLength),
    );
    final salt = base64Encode(header.kdf.salt);
    final replacement = base64Encode(
      Uint8List.fromList(List<int>.filled(packageSaltLength, 7)),
    );
    expect(headerText.contains(salt), isTrue);
    final tampered = headerText.replaceFirst(salt, replacement);
    bytes.setRange(
      headerStart,
      headerStart + headerLength,
      utf8.encode(tampered),
    );
    await File(packagePath).writeAsBytes(bytes, flush: true);
    await expectLater(
      () => PackageReader.open(
        packagePath,
        passphrase: testPassphrase,
        packageKdf: testKdf,
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.kind,
          'kind',
          MigrationFailureKind.passphrase,
        ),
      ),
    );
  });

  test('tampered ciphertext fails GCM authentication', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    final chunkOffset = firstChunkOffset(bytes);
    // Skip record header (8) and nonce (12), flip one ciphertext byte.
    final target = chunkOffset + 8 + packageNonceLength + 3;
    bytes[target] = bytes[target] ^ 0x40;
    await File(packagePath).writeAsBytes(bytes, flush: true);

    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await expectLater(
        reader.readManifest(),
        throwsA(
          isA<MigrationException>()
              .having(
                (error) => error.kind,
                'kind',
                MigrationFailureKind.corrupted,
              )
              .having((error) => error.exitCode, 'exitCode', 3),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('tampered chunk index is rejected even with valid ciphertext', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    final chunkOffset = firstChunkOffset(bytes);
    expect(readU32(bytes, chunkOffset + 4), 0);
    writeU32(bytes, chunkOffset + 4, 1);
    await File(packagePath).writeAsBytes(bytes, flush: true);

    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await expectLater(
        reader.readManifest(),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.code,
            'code',
            'chunk_index_mismatch',
          ),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('truncated package fails closed', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    await File(
      packagePath,
    ).writeAsBytes(bytes.sublist(0, bytes.length - 7), flush: true);
    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await expectLater(
        reader.readManifest().then(
          (_) => reader.forEachPayloadMember((member) => member.readAll()),
        ),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.kind,
            'kind',
            MigrationFailureKind.corrupted,
          ),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('appended trailing bytes are rejected', () async {
    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    await File(packagePath).writeAsBytes([...bytes, ...u32(0)], flush: true);
    final reader = await PackageReader.open(
      packagePath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await reader.readManifest();
      await expectLater(
        reader.forEachPayloadMember((member) => member.readAll()),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.kind,
            'kind',
            MigrationFailureKind.corrupted,
          ),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('bad magic and absurd header length are rejected', () async {
    final badMagic = '${dir.path}/bad-magic.jyhostpkg';
    await File(badMagic).writeAsBytes(utf8.encode('JYHOSTPKG0\n0000'));
    await expectLater(
      () => PackageReader.open(
        badMagic,
        passphrase: testPassphrase,
        packageKdf: testKdf,
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'package_magic_invalid',
        ),
      ),
    );

    await writeSamplePackage();
    final packagePath = '${dir.path}/sample.jyhostpkg';
    final bytes = await File(packagePath).readAsBytes();
    writeU32(bytes, utf8.encode(packageMagic).length, 0xFFFFFFFF);
    await File(packagePath).writeAsBytes(bytes, flush: true);
    await expectLater(
      () => PackageReader.open(
        packagePath,
        passphrase: testPassphrase,
        packageKdf: testKdf,
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'header_invalid',
        ),
      ),
    );
  });

  test('writer refuses path traversal and duplicate members', () async {
    final packagePath = '${dir.path}/evil.jyhostpkg';
    await expectLater(
      () => writeMigrationPackage(
        outputPath: packagePath,
        header: header,
        keyMaterial: material,
        members: [
          BytesPackageMember(path: '../evil', bytes: [1, 2, 3]),
        ],
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.kind,
          'kind',
          MigrationFailureKind.usage,
        ),
      ),
    );
    expect(await File(packagePath).exists(), isFalse);
    await expectLater(
      () => writeMigrationPackage(
        outputPath: packagePath,
        header: header,
        keyMaterial: material,
        members: [
          BytesPackageMember(path: 'host.env', bytes: [1]),
          BytesPackageMember(path: 'host.env', bytes: [2]),
        ],
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'member_duplicate',
        ),
      ),
    );
    expect(await File(packagePath).exists(), isFalse);
  });

  test('reader rejects hostile manifest paths and digests', () async {
    // Traversal path in a structurally valid manifest.
    final traversalPath = '${dir.path}/traversal.jyhostpkg';
    await writeRawPackage(
      packagePath: traversalPath,
      header: header,
      material: material,
      members: [RawMember('../evil.txt', utf8.encode('pwn'))],
    );
    await expectReaderCorrupted(traversalPath, 'member_path_traversal');

    // Absolute path.
    final absolutePath = '${dir.path}/absolute.jyhostpkg';
    await writeRawPackage(
      packagePath: absolutePath,
      header: header,
      material: material,
      members: [RawMember('/etc/evil', utf8.encode('pwn'))],
    );
    await expectReaderCorrupted(absolutePath, 'member_path_invalid');

    // Duplicate manifest entries.
    final duplicatePath = '${dir.path}/duplicate.jyhostpkg';
    await writeRawPackage(
      packagePath: duplicatePath,
      header: header,
      material: material,
      members: [
        RawMember('host.env', utf8.encode('A')),
        RawMember('host.env', utf8.encode('B')),
      ],
    );
    await expectReaderCorrupted(duplicatePath, 'manifest_invalid');

    // Manifest hash does not match the actual bytes.
    final hashPath = '${dir.path}/hash.jyhostpkg';
    await writeRawPackage(
      packagePath: hashPath,
      header: header,
      material: material,
      members: [
        RawMember(
          'host.env',
          utf8.encode('evil'),
          sha256Override:
              '0000000000000000000000000000000000000000000000000000000000000000',
        ),
      ],
    );
    final reader = await PackageReader.open(
      hashPath,
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      await reader.readManifest();
      await expectLater(
        reader.forEachPayloadMember((member) => member.readAll()),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.code,
            'code',
            'member_hash_mismatch',
          ),
        ),
      );
    } finally {
      await reader.close();
    }
  });

  test('member path validator accepts documented host layout only', () {
    expect(validateImportMemberPath('host.sqlite'), 'host.sqlite');
    expect(validateImportMemberPath('kek.bin'), 'kek.bin');
    expect(validateImportMemberPath('host.env'), 'host.env');
    expect(validateImportMemberPath('voice-vendor.json'), 'voice-vendor.json');
    expect(validateImportMemberPath('media/abc/def'), 'media/abc/def');
    expect(
      validateImportMemberPath('logs/2026-12-03.log'),
      'logs/2026-12-03.log',
    );
    for (final path in [
      '../evil',
      'media/../../evil',
      '/abs',
      'C:/windows/evil',
      'media\\evil',
      'evil.txt',
      'media/',
      'logs/',
    ]) {
      expect(
        () => validateImportMemberPath(path),
        throwsA(isA<MigrationException>()),
        reason: path,
      );
    }
    expect(isAllowedImportMember('media/x/y.png'), isTrue);
    expect(isAllowedImportMember('other/x'), isFalse);
  });
}

Future<void> expectReaderCorrupted(String packagePath, String code) async {
  final reader = await PackageReader.open(
    packagePath,
    passphrase: testPassphrase,
    packageKdf: testKdf,
  );
  try {
    await expectLater(
      reader.readManifest(),
      throwsA(
        isA<MigrationException>()
            .having((error) => error.code, 'code', code)
            .having((error) => error.exitCode, 'exitCode', 3),
      ),
    );
  } finally {
    await reader.close();
  }
}
