/// Package member path validation.
///
/// Every member path inside a package is a relative POSIX-style path
/// (`media/<owner>/<id>`). Validation is deliberately fail-closed: extraction
/// must never be able to write outside the staging directory, and import must
/// reject members that are not part of the documented host data layout.
library;

import 'dart:io';

import 'migration_errors.dart';
import 'package_crypto.dart';

/// Members that import/drill may materialise on disk (manifest handled apart).
const Set<String> _exactImportMembers = {
  'host.sqlite',
  'kek.bin',
  'host.env',
  'voice-vendor.json',
};

const List<String> _importMemberPrefixes = ['media/', 'logs/'];

const Set<String> _windowsReservedNames = {
  'con',
  'prn',
  'aux',
  'nul',
  'com1',
  'com2',
  'com3',
  'com4',
  'com5',
  'com6',
  'com7',
  'com8',
  'com9',
  'lpt1',
  'lpt2',
  'lpt3',
  'lpt4',
  'lpt5',
  'lpt6',
  'lpt7',
  'lpt8',
  'lpt9',
  'conin\$',
  'conout\$',
};

/// Validates a generic package member path and returns it unchanged.
///
/// Throws [MigrationException] with kind `corrupted` so package parsing
/// surfaces as exit code 3.
String validatePackageMemberPath(String path) {
  if (path.isEmpty || path.length > packageMaxMemberPathChars) {
    throw const MigrationException.corrupted(
      'member_path_invalid',
      '包成员路径为空或过长',
    );
  }
  for (final codeUnit in path.codeUnits) {
    if (codeUnit < 0x20 || codeUnit == 0x7f) {
      throw const MigrationException.corrupted(
        'member_path_invalid',
        '包成员路径包含控制字符',
      );
    }
  }
  if (path.startsWith('/') || path.contains('\\') || path.contains(':')) {
    throw const MigrationException.corrupted(
      'member_path_invalid',
      '包成员路径必须是相对 POSIX 路径（拒绝绝对路径/反斜杠/冒号）',
    );
  }
  final segments = path.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw const MigrationException.corrupted(
        'member_path_traversal',
        '包成员路径包含空段或 .. 段（路径穿越）',
      );
    }
    if (segment.length > packageMaxMemberPathSegmentChars) {
      throw const MigrationException.corrupted(
        'member_path_invalid',
        '包成员路径段过长',
      );
    }
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      throw const MigrationException.corrupted(
        'member_path_invalid',
        '包成员路径段不能以点或空格结尾',
      );
    }
    final base = segment.contains('.')
        ? segment.substring(0, segment.indexOf('.'))
        : segment;
    if (_windowsReservedNames.contains(base.toLowerCase())) {
      throw const MigrationException.corrupted(
        'member_path_invalid',
        '包成员路径使用 Windows 保留设备名',
      );
    }
  }
  return path;
}

/// Validates that [path] is part of the documented host data layout.
///
/// `manifest.json` is not a payload member. Unknown roots are rejected so a
/// malicious package cannot drop arbitrary files into a restored host.
String validateImportMemberPath(String path) {
  validatePackageMemberPath(path);
  if (_exactImportMembers.contains(path)) return path;
  for (final prefix in _importMemberPrefixes) {
    if (path.startsWith(prefix) && path.length > prefix.length) return path;
  }
  throw const MigrationException.corrupted(
    'member_not_allowed',
    '包内包含宿主数据布局之外的成员，拒绝导入',
  );
}

/// True when [path] is an allowed import member.
bool isAllowedImportMember(String path) {
  try {
    validateImportMemberPath(path);
    return true;
  } on MigrationException {
    return false;
  }
}

/// Joins a validated relative member path onto [root] using the native
/// separator. Callers must pass a path that passed validation.
String localPathForMember(String root, String memberPath) {
  final segments = memberPath.split('/');
  return [root, ...segments].join(Platform.pathSeparator);
}

/// Builds a member path from a directory-relative path.
///
/// Used by the exporter when walking `media/` and `logs/`. Files whose name
/// cannot be represented safely are rejected (fail-closed).
String memberPathForFile(Directory root, File file) {
  final rootPath = root.absolute.path;
  final filePath = file.absolute.path;
  final relative = filePath.startsWith('$rootPath${Platform.pathSeparator}')
      ? filePath.substring(rootPath.length + Platform.pathSeparator.length)
      : filePath.substring(rootPath.length);
  final normalized = relative
      .split(Platform.pathSeparator)
      .where((segment) => segment.isNotEmpty)
      .join('/');
  return validatePackageMemberPath(normalized);
}
