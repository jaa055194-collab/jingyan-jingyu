/// Plaintext package header and encrypted-payload manifest for format v1.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'member_paths.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';

final class PackageSourceInfo {
  const PackageSourceInfo({
    required this.platform,
    required this.hostVersion,
    required this.dataDirName,
  });

  final String platform;
  final String hostVersion;
  final String dataDirName;

  Map<String, Object?> toJson() => {
    'platform': platform,
    'hostVersion': hostVersion,
    'dataDirName': dataDirName,
  };

  static PackageSourceInfo fromJson(Object? value) {
    final map = _requireStringMap(value, 'source');
    return PackageSourceInfo(
      platform: _requireString(map, 'platform'),
      hostVersion: _requireString(map, 'hostVersion'),
      dataDirName: _requireString(map, 'dataDirName'),
    );
  }
}

final class PackageDatabaseInfo {
  const PackageDatabaseInfo({
    required this.userVersion,
    required this.integrityCheck,
    required this.schemaVersion,
    required this.migrationCount,
    required this.tableCounts,
  });

  final int userVersion;
  final String integrityCheck;
  final int schemaVersion;
  final int migrationCount;
  final Map<String, int> tableCounts;

  Map<String, Object?> toJson() => {
    'userVersion': userVersion,
    'integrityCheck': integrityCheck,
    'schemaVersion': schemaVersion,
    'migrationCount': migrationCount,
    'tableCounts': tableCounts,
  };

  static PackageDatabaseInfo fromJson(Object? value) {
    final map = _requireStringMap(value, 'database');
    final rawCounts = map['tableCounts'];
    final counts = <String, int>{};
    if (rawCounts != null) {
      final countsMap = _requireStringMap(rawCounts, 'database.tableCounts');
      if (countsMap.length > 5000) {
        throw const MigrationException.corrupted('header_invalid', '包头表计数条目过多');
      }
      for (final entry in countsMap.entries) {
        final count = entry.value;
        if (count is! int || count < 0) {
          throw const MigrationException.corrupted(
            'header_invalid',
            '包头表计数不是非负整数',
          );
        }
        counts[entry.key] = count;
      }
    }
    return PackageDatabaseInfo(
      userVersion: _requireNonNegativeInt(map, 'userVersion'),
      integrityCheck: _requireString(map, 'integrityCheck'),
      schemaVersion: _optionalNonNegativeInt(map, 'schemaVersion'),
      migrationCount: _optionalNonNegativeInt(map, 'migrationCount'),
      tableCounts: Map<String, int>.unmodifiable(counts),
    );
  }
}

final class PackageKdfInfo {
  const PackageKdfInfo({
    required this.name,
    required this.iterations,
    required this.salt,
    required this.verifier,
  });

  final String name;
  final int iterations;
  final Uint8List salt;
  final String verifier;

  Map<String, Object?> toJson() => {
    'name': name,
    'iterations': iterations,
    'salt': base64Encode(salt),
    'verifier': verifier,
  };

  static PackageKdfInfo fromJson(Object? value) {
    final map = _requireStringMap(value, 'kdf');
    final name = _requireString(map, 'name');
    if (name != packageKdfName) {
      throw const MigrationException.corrupted(
        'header_unsupported',
        '不支持的包 KDF 算法',
      );
    }
    final iterations = _requireNonNegativeInt(map, 'iterations');
    if (iterations < packageMinKdfIterations ||
        iterations > packageMaxKdfIterations) {
      throw const MigrationException.corrupted(
        'kdf_iterations_invalid',
        '包头 KDF 迭代次数超出允许范围',
      );
    }
    final salt = _requireBase64(map, 'salt');
    if (salt.length != packageSaltLength) {
      throw const MigrationException.corrupted(
        'kdf_salt_invalid',
        '包头 KDF 盐长度非法',
      );
    }
    final verifier = _requireBase64String(map, 'verifier');
    final verifierBytes = base64Decode(verifier);
    if (verifierBytes.length != 16 || base64Encode(verifierBytes) != verifier) {
      throw const MigrationException.corrupted(
        'header_invalid',
        '包头 KDF 校验值非法',
      );
    }
    return PackageKdfInfo(
      name: name,
      iterations: iterations,
      salt: salt,
      verifier: verifier,
    );
  }
}

final class PackageCipherInfo {
  const PackageCipherInfo({required this.name, required this.chunkSize});

  final String name;
  final int chunkSize;

  Map<String, Object?> toJson() => {'name': name, 'chunkSize': chunkSize};

  static PackageCipherInfo fromJson(Object? value) {
    final map = _requireStringMap(value, 'cipher');
    final name = _requireString(map, 'name');
    final chunkSize = _requireNonNegativeInt(map, 'chunkSize');
    if (name != packageCipherName || chunkSize != packageChunkSize) {
      throw const MigrationException.corrupted(
        'header_unsupported',
        '不支持的包分块加密算法或分块大小',
      );
    }
    return PackageCipherInfo(name: name, chunkSize: chunkSize);
  }
}

/// Decoded plaintext header (not yet authenticated; [PackageManifest] binds it
/// through `headerSha256`).
final class PackageHeader {
  const PackageHeader({
    required this.version,
    required this.createdAt,
    required this.packageId,
    required this.source,
    required this.database,
    required this.kdf,
    required this.cipher,
  });

  final int version;
  final String createdAt;
  final String packageId;
  final PackageSourceInfo source;
  final PackageDatabaseInfo database;
  final PackageKdfInfo kdf;
  final PackageCipherInfo cipher;

  Map<String, Object?> toJson() => {
    'format': packageFormat,
    'version': version,
    'createdAt': createdAt,
    'packageId': packageId,
    'source': source.toJson(),
    'database': database.toJson(),
    'kdf': kdf.toJson(),
    'cipher': cipher.toJson(),
  };

  /// Canonical plaintext header bytes that are hashed into the manifest.
  Uint8List encode() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  /// Builds key material for this header's salt/iterations.
  PackageKeyMaterial deriveKey(
    List<int> passphrase, {
    PackageKdf packageKdf = const Pbkdf2PackageKdf(),
  }) => preparePackageKey(
    passphrase,
    salt: kdf.salt,
    iterations: kdf.iterations,
    kdf: packageKdf,
  );

  static PackageHeader decode(Uint8List bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const MigrationException.corrupted(
        'header_invalid',
        '包头不是合法的 UTF-8 JSON',
      );
    }
    final map = _requireStringMap(decoded, 'header');
    if (_requireString(map, 'format') != packageFormat) {
      throw const MigrationException.corrupted(
        'header_unsupported',
        '不是鲸言鲸语宿主迁移包',
      );
    }
    final version = _requireNonNegativeInt(map, 'version');
    if (version != packageFormatVersion) {
      throw const MigrationException.corrupted(
        'header_unsupported',
        '不支持的迁移包版本',
      );
    }
    final createdAt = _requireString(map, 'createdAt');
    if (createdAt.length > 64 || DateTime.tryParse(createdAt) == null) {
      throw const MigrationException.corrupted('header_invalid', '包头创建时间非法');
    }
    final packageId = _requireString(map, 'packageId');
    final Uint8List packageIdBytes;
    try {
      packageIdBytes = base64Decode(packageId);
    } on FormatException {
      throw const MigrationException.corrupted(
        'header_invalid',
        '包头 packageId 不是合法 base64',
      );
    }
    if (packageIdBytes.length != packageIdLength ||
        base64Encode(packageIdBytes) != packageId) {
      throw const MigrationException.corrupted(
        'header_invalid',
        '包头 packageId 非法',
      );
    }
    return PackageHeader(
      version: version,
      createdAt: createdAt,
      packageId: packageId,
      source: PackageSourceInfo.fromJson(map['source']),
      database: PackageDatabaseInfo.fromJson(map['database']),
      kdf: PackageKdfInfo.fromJson(map['kdf']),
      cipher: PackageCipherInfo.fromJson(map['cipher']),
    );
  }
}

final class PackageManifestMember {
  const PackageManifestMember({
    required this.path,
    required this.size,
    required this.sha256,
    required this.mode,
  });

  final String path;
  final int size;
  final String sha256;
  final String mode;

  Map<String, Object?> toJson() => {
    'path': path,
    'size': size,
    'sha256': sha256,
    'mode': mode,
  };

  static PackageManifestMember fromJson(Object? value) {
    final map = _requireStringMap(value, 'manifest.member');
    final path = validatePackageMemberPath(_requireString(map, 'path'));
    if (path == 'manifest.json') {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单不能把自身列为成员',
      );
    }
    final size = _requireNonNegativeInt(map, 'size');
    if (size > packageMaxMemberBytes) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单成员大小超出上限',
      );
    }
    final digest = _requireString(map, 'sha256');
    if (!_sha256Pattern.hasMatch(digest)) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单成员 SHA-256 格式非法',
      );
    }
    final mode = map.containsKey('mode') ? _requireString(map, 'mode') : '0600';
    if (!_modePattern.hasMatch(mode)) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单成员权限标记非法',
      );
    }
    return PackageManifestMember(
      path: path,
      size: size,
      sha256: digest,
      mode: mode,
    );
  }
}

final class PackageManifest {
  const PackageManifest({
    required this.createdAt,
    required this.packageId,
    required this.headerSha256,
    required this.members,
  });

  final String createdAt;
  final String packageId;
  final String headerSha256;
  final List<PackageManifestMember> members;

  Map<String, Object?> toJson() => {
    'format': 'jingyu-host-package-manifest',
    'version': packageFormatVersion,
    'createdAt': createdAt,
    'packageId': packageId,
    'headerSha256': headerSha256,
    'members': [for (final member in members) member.toJson()],
  };

  Uint8List encode() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  static PackageManifest decode(Uint8List bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单不是合法的 UTF-8 JSON',
      );
    }
    final map = _requireStringMap(decoded, 'manifest');
    if (_requireString(map, 'format') != 'jingyu-host-package-manifest') {
      throw const MigrationException.corrupted('manifest_invalid', '清单格式标识非法');
    }
    final version = _requireNonNegativeInt(map, 'version');
    if (version != packageFormatVersion) {
      throw const MigrationException.corrupted('manifest_invalid', '清单版本非法');
    }
    final headerSha256 = _requireString(map, 'headerSha256');
    if (!_sha256Pattern.hasMatch(headerSha256)) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单包头摘要格式非法',
      );
    }
    final rawMembers = map['members'];
    if (rawMembers is! List) {
      throw const MigrationException.corrupted('manifest_invalid', '清单缺少成员列表');
    }
    if (rawMembers.length > packageMaxMembers) {
      throw const MigrationException.corrupted(
        'manifest_invalid',
        '清单成员数量超出上限',
      );
    }
    final members = <PackageManifestMember>[];
    final seen = <String>{};
    for (final rawMember in rawMembers) {
      final member = PackageManifestMember.fromJson(rawMember);
      if (!seen.add(member.path)) {
        throw const MigrationException.corrupted(
          'manifest_invalid',
          '清单包含重复成员路径',
        );
      }
      members.add(member);
    }
    return PackageManifest(
      createdAt: _requireString(map, 'createdAt'),
      packageId: _requireString(map, 'packageId'),
      headerSha256: headerSha256,
      members: List.unmodifiable(members),
    );
  }
}

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _modePattern = RegExp(r'^0[0-7]{3}$');

Map<String, Object?> _requireStringMap(Object? value, String field) {
  if (value is Map<Object?, Object?>) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw MigrationException.corrupted('header_invalid', '$field 含非字符串键');
      }
      result[key] = entry.value;
    }
    return result;
  }
  throw MigrationException.corrupted('header_invalid', '$field 必须是 JSON 对象');
}

String _requireString(Map<String, Object?> map, String field) {
  final value = map[field];
  if (value is! String || value.length > 4096) {
    throw MigrationException.corrupted('header_invalid', '$field 必须是有界字符串');
  }
  return value;
}

int _requireNonNegativeInt(Map<String, Object?> map, String field) {
  final value = map[field];
  if (value is! int || value < 0) {
    throw MigrationException.corrupted('header_invalid', '$field 必须是非负整数');
  }
  return value;
}

int _optionalNonNegativeInt(Map<String, Object?> map, String field) {
  if (!map.containsKey(field)) return 0;
  return _requireNonNegativeInt(map, field);
}

Uint8List _requireBase64(Map<String, Object?> map, String field) {
  final value = _requireString(map, field);
  try {
    final bytes = base64Decode(value);
    if (base64Encode(bytes) != value) {
      throw const FormatException();
    }
    return bytes;
  } on FormatException {
    throw MigrationException.corrupted('header_invalid', '$field 不是规范 base64');
  }
}

String _requireBase64String(Map<String, Object?> map, String field) {
  _requireBase64(map, field);
  return map[field]! as String;
}
