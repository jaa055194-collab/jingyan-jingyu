/// R3/E2 备份归档的严格 tar 层（ustar，仅常规文件，成员白名单）。
///
/// 归档成员名由本层**生成**（`host.sqlite`、`host.sqlite.kek`、`manifest.json`、
/// `media/<attachmentId>`、`vrm/<ownerId>/<assetId>`），读取时逐字节核对
/// 名字/类型/校验和/填充，拒绝任何白名单外成员、符号链接、重复成员、截断或
/// 试验性扩展头。明文 tar 只在暂存目录存在，发布的只有 age 密文。
///
/// 生产 `age_sqlite_recovery.dart` 的恢复读取器保持独立（只认旧两成员对）；
/// 本层为 FR-64 备份/恢复演练服务。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const String backupDatabaseMember = 'host.sqlite';
const String backupKeyMember = 'host.sqlite.kek';
const String backupManifestMember = 'manifest.json';
const String _mediaPrefix = 'media/';
const String _vrmPrefix = 'vrm/';
const int _block = 512;
const int _defaultMaxMemberBytes = 1 << 30; // 1 GiB
const int _defaultMaxTotalBytes = 1 << 31; // 2 GiB
const int _defaultMaxMembers = 200000;

/// 归档结构非法/与白名单不符。
class BackupTarException implements Exception {
  const BackupTarException(this.reason);

  /// 安全类别码（`archive_members`、`archive_truncated`、`archive_checksum` 等）。
  final String reason;

  @override
  String toString() => 'BackupTarException($reason)';
}

final RegExp _safeSegment = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,95}$');

bool _safeId(String value) =>
    _safeSegment.hasMatch(value) && !value.contains('..');

/// 附件成员名（`media/<attachmentId>`）。
String backupMediaMember(String attachmentId) =>
    '$_mediaPrefix$attachmentId';

/// VRM 成员名（`vrm/<ownerId>/<assetId>`）。
String backupVrmMember(String ownerId, String assetId) =>
    '$_vrmPrefix$ownerId/$assetId';

/// 成员名是否在白名单内（生成的、安全的、无路径穿越）。
bool isBackupMemberName(String name) {
  if (name == backupDatabaseMember ||
      name == backupKeyMember ||
      name == backupManifestMember) {
    return true;
  }
  if (name.startsWith(_mediaPrefix)) {
    return _safeId(name.substring(_mediaPrefix.length));
  }
  if (name.startsWith(_vrmPrefix)) {
    final rest = name.substring(_vrmPrefix.length);
    final parts = rest.split('/');
    return parts.length == 2 && _safeId(parts[0]) && _safeId(parts[1]);
  }
  return false;
}

/// 归档成员输入：文件（流式）或内存字节。
class BackupTarMember {
  const BackupTarMember.file(this.name, File this.file)
    : bytes = null,
      size = null;

  const BackupTarMember.bytes(this.name, List<int> this.bytes)
    : file = null,
      size = null;

  final String name;
  final File? file;
  final List<int>? bytes;
  final int? size;
}

/// 写一个 ustar 归档（确定性：固定顺序、固定 mode/mtime/uid/gid）。
Future<void> writeBackupTar(File out, List<BackupTarMember> members) async {
  final ordered = [...members]..sort((a, b) {
    final byRank = _rank(a.name).compareTo(_rank(b.name));
    return byRank != 0 ? byRank : a.name.compareTo(b.name);
  });
  final seen = <String>{};
  for (final member in ordered) {
    if (!isBackupMemberName(member.name)) {
      throw const BackupTarException('archive_members');
    }
    if (!seen.add(member.name)) {
      throw const BackupTarException('archive_duplicate_member');
    }
  }
  await out.parent.create(recursive: true);
  final sink = await out.open(mode: FileMode.writeOnly);
  try {
    for (final member in ordered) {
      final bytes = member.bytes;
      final file = member.file;
      final int size;
      if (bytes != null) {
        size = bytes.length;
      } else if (file != null) {
        size = await file.length();
      } else {
        throw const BackupTarException('archive_member_source');
      }
      if (size < 0) throw const BackupTarException('archive_member_source');
      await sink.writeFrom(_header(member.name, size), 0, _block);
      if (bytes != null) {
        if (bytes.isNotEmpty) await sink.writeFrom(bytes, 0, bytes.length);
      } else {
        final input = await file!.open(mode: FileMode.read);
        try {
          var remaining = size;
          while (remaining > 0) {
            final chunk = await input.read(
              remaining < 1 << 20 ? remaining : 1 << 20,
            );
            if (chunk.isEmpty) {
              throw const BackupTarException('archive_member_short');
            }
            await sink.writeFrom(chunk, 0, chunk.length);
            remaining -= chunk.length;
          }
        } finally {
          await input.close();
        }
      }
      final pad = (_block - (size % _block)) % _block;
      if (pad > 0) await sink.writeFrom(_zeros, 0, pad);
    }
    // 两个全零块结束归档。
    await sink.writeFrom(_zeros, 0, _block);
    await sink.writeFrom(_zeros, 0, _block);
    await sink.flush();
  } finally {
    await sink.close();
  }
}

/// 只校验并计算成员摘要（不落盘、不整份读入内存）。
Future<Map<String, ({int size, String sha256})>> inspectBackupTar(
  File archive, {
  int maxTotalBytes = _defaultMaxTotalBytes,
  int maxMemberBytes = _defaultMaxMemberBytes,
  int maxMembers = _defaultMaxMembers,
}) async {
  final result = <String, ({int size, String sha256})>{};
  await _scan(
    archive,
    maxTotalBytes: maxTotalBytes,
    maxMemberBytes: maxMemberBytes,
    maxMembers: maxMembers,
    onMember: (name, info, _) async {
      result[name] = info;
    },
  );
  return result;
}

/// 校验并把白名单成员解到 [target]（先清空目标？不：调用方保证隔离空目录）。
///
/// 只创建白名单映射出的安全相对路径（`media/<id>`、`vrm/<owner>/<asset>`、
/// 三个固定根文件）；任何成员名都不会直接作为路径使用。
Future<void> extractBackupTar(
  File archive,
  Directory target, {
  Set<String>? only,
  int maxTotalBytes = _defaultMaxTotalBytes,
  int maxMemberBytes = _defaultMaxMemberBytes,
  int maxMembers = _defaultMaxMembers,
}) async {
  await target.create(recursive: true);
  await _scan(
    archive,
    maxTotalBytes: maxTotalBytes,
    maxMemberBytes: maxMemberBytes,
    maxMembers: maxMembers,
    onMember: (name, info, RandomAccessFile raw) async {
      if (only != null && !only.contains(name)) return;
      final path = _extractPath(target.path, name);
      final out = File(path);
      await out.parent.create(recursive: true);
      final sink = await out.open(mode: FileMode.writeOnly);
      try {
        var remaining = info.size;
        while (remaining > 0) {
          final chunk = await raw.read(
            remaining < 1 << 20 ? remaining : 1 << 20,
          );
          if (chunk.isEmpty) throw const BackupTarException('archive_truncated');
          await sink.writeFrom(chunk, 0, chunk.length);
          remaining -= chunk.length;
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    },
  );
}

String _extractPath(String root, String name) {
  final sep = Platform.pathSeparator;
  if (name == backupDatabaseMember ||
      name == backupKeyMember ||
      name == backupManifestMember) {
    return '$root$sep$name';
  }
  final parts = name.split('/');
  // 名字已由 isBackupMemberName 约束为安全字符，这里再断言一次。
  for (final part in parts) {
    if (!_safeId(part)) throw const BackupTarException('archive_members');
  }
  return '$root$sep${parts.join(sep)}';
}

Future<void> _scan(
  File archive, {
  required int maxTotalBytes,
  required int maxMemberBytes,
  required int maxMembers,
  required Future<void> Function(
    String name,
    ({int size, String sha256}) info,
    RandomAccessFile raw,
  )
  onMember,
}) async {
  final length = await archive.length();
  if (length < 2 * _block || length % _block != 0) {
    throw const BackupTarException('archive_truncated');
  }
  if (length > maxTotalBytes) {
    throw const BackupTarException('archive_too_large');
  }
  final raw = await archive.open(mode: FileMode.read);
  try {
    var offset = 0;
    var totalPayload = 0;
    var members = 0;
    final seen = <String>{};
    while (true) {
      if (length - offset < _block) {
        throw const BackupTarException('archive_truncated');
      }
      final header = await _readExact(raw, _block);
      offset += _block;
      if (_allZero(header)) {
        // 结束：必须还有第二个全零块，且其后正好 EOF。
        if (length - offset != _block) {
          throw const BackupTarException('archive_trailing_data');
        }
        final trailer = await _readExact(raw, _block);
        if (!_allZero(trailer)) {
          throw const BackupTarException('archive_members');
        }
        offset += _block;
        if (members == 0) throw const BackupTarException('archive_members');
        return;
      }
      final name = _parseHeader(header);
      if (!isBackupMemberName(name) || !seen.add(name)) {
        throw const BackupTarException('archive_members');
      }
      if (++members > maxMembers) {
        throw const BackupTarException('archive_too_many_members');
      }
      final size = _octal(header, 124, 136);
      if (size < 0 || size > maxMemberBytes) {
        throw const BackupTarException('archive_member_size');
      }
      totalPayload += size;
      if (totalPayload > maxTotalBytes) {
        throw const BackupTarException('archive_too_large');
      }
      final padded = ((size + _block - 1) ~/ _block) * _block;
      if (length - offset < padded) {
        throw const BackupTarException('archive_truncated');
      }
      // 通过一个受限的只读视图把当前成员的内容交给回调（不复制整个文件）。
      final info = await _digestMember(raw, size, offset);
      await raw.setPosition(offset);
      await onMember(name, info, raw);
      // 回调按顺序读取了恰好 size 字节；跳到补齐后的下一块。
      await raw.setPosition(offset + padded);
      offset += padded;
    }
  } finally {
    await raw.close();
  }
}

Future<({int size, String sha256})> _digestMember(
  RandomAccessFile raw,
  int size,
  int start,
) async {
  await raw.setPosition(start);
  final capture = _DigestCapture();
  final sink = sha256.startChunkedConversion(capture);
  var remaining = size;
  while (remaining > 0) {
    final chunk = await raw.read(remaining < 1 << 20 ? remaining : 1 << 20);
    if (chunk.isEmpty) throw const BackupTarException('archive_truncated');
    sink.add(chunk);
    remaining -= chunk.length;
  }
  sink.close();
  // 校验补齐零字节。
  final pad = (_block - (size % _block)) % _block;
  if (pad > 0) {
    final padding = await raw.read(pad);
    if (padding.length != pad || padding.any((b) => b != 0)) {
      throw const BackupTarException('archive_padding');
    }
  }
  return (size: size, sha256: capture.digest.toString());
}

Future<Uint8List> _readExact(RandomAccessFile raw, int count) async {
  final out = BytesBuilder(copy: false);
  while (out.length < count) {
    final chunk = await raw.read(count - out.length);
    if (chunk.isEmpty) throw const BackupTarException('archive_truncated');
    out.add(chunk);
  }
  return out.takeBytes();
}

int _rank(String name) {
  if (name == backupDatabaseMember) return 0;
  if (name == backupKeyMember) return 1;
  if (name == backupManifestMember) return 2;
  if (name.startsWith(_mediaPrefix)) return 3;
  return 4;
}

final Uint8List _zeros = Uint8List(_block);

bool _allZero(Uint8List bytes) {
  for (final byte in bytes) {
    if (byte != 0) return false;
  }
  return true;
}

Uint8List _header(String name, int size) {
  final encoded = ascii.encode(name);
  if (encoded.length > 100) throw const BackupTarException('archive_members');
  if (size > 0x1ffffffff) {
    throw const BackupTarException('archive_member_size');
  }
  final header = Uint8List(_block);
  header.setRange(0, encoded.length, encoded);
  _setField(header, 100, 8, _octalText(0x1a4, 7)); // mode 0644
  _setField(header, 108, 8, _octalText(0, 7)); // uid
  _setField(header, 116, 8, _octalText(0, 7)); // gid
  _setField(header, 124, 12, _octalText(size, 11)); // size
  _setField(header, 136, 12, _octalText(0, 11)); // mtime 0（确定性）
  for (var i = 148; i < 156; i++) {
    header[i] = 0x20;
  }
  header[156] = 0x30; // typeflag '0'：常规文件
  header.setRange(257, 263, ascii.encode('ustar\x00'));
  header[263] = 0x30;
  header[264] = 0x30;
  _setField(header, 329, 8, _octalText(0, 7));
  _setField(header, 337, 8, _octalText(0, 7));
  var checksum = 0;
  for (final byte in header) {
    checksum += byte;
  }
  final sum = checksum.toRadixString(8).padLeft(6, '0');
  for (var i = 0; i < 6; i++) {
    header[148 + i] = sum.codeUnitAt(i);
  }
  header[154] = 0;
  header[155] = 0x20;
  return header;
}

List<int> _octalText(int value, int width) {
  final text = value.toRadixString(8).padLeft(width, '0');
  if (text.length > width) {
    throw const BackupTarException('archive_member_size');
  }
  return [...ascii.encode(text), 0];
}

void _setField(Uint8List header, int start, int width, List<int> value) {
  if (value.length != width) {
    throw const BackupTarException('archive_members');
  }
  header.setRange(start, start + width, value);
}

String _parseHeader(Uint8List header) {
  // 校验和。
  var sum = 0;
  for (var i = 0; i < _block; i++) {
    sum += i >= 148 && i < 156 ? 0x20 : header[i];
  }
  if (_octal(header, 148, 156) != sum) {
    throw const BackupTarException('archive_checksum');
  }
  if (header[156] != 0x30 && header[156] != 0) {
    throw const BackupTarException('archive_members');
  }
  if (!_exact(header, 257, 6, 'ustar\x00') ||
      header[263] != 0x30 ||
      header[264] != 0x30) {
    throw const BackupTarException('archive_members');
  }
  if (!_allZeroRange(header, 157, 257) ||
      !_allZeroRange(header, 265, 329) ||
      !_allZeroRange(header, 345, 512)) {
    throw const BackupTarException('archive_members');
  }
  if (_octal(header, 100, 108) != 0x1a4 ||
      _octal(header, 108, 116) != 0 ||
      _octal(header, 116, 124) != 0 ||
      _octal(header, 136, 148) != 0 ||
      _octal(header, 329, 337) != 0 ||
      _octal(header, 337, 345) != 0) {
    throw const BackupTarException('archive_members');
  }
  var end = 0;
  while (end < 100 && header[end] != 0) {
    end++;
  }
  if (end == 0) throw const BackupTarException('archive_members');
  for (var i = end; i < 100; i++) {
    if (header[i] != 0) throw const BackupTarException('archive_members');
  }
  return ascii.decode(header.sublist(0, end));
}

bool _exact(Uint8List bytes, int start, int length, String expected) {
  for (var i = 0; i < expected.length; i++) {
    if (bytes[start + i] != expected.codeUnitAt(i)) return false;
  }
  return true;
}

bool _allZeroRange(Uint8List bytes, int start, int end) {
  for (var i = start; i < end; i++) {
    if (bytes[i] != 0) return false;
  }
  return true;
}

int _octal(Uint8List bytes, int start, int end) {
  final field = latin1.decode(Uint8List.sublistView(bytes, start, end));
  final match = RegExp(r'^ *([0-7]+)[\x00 ]+$').firstMatch(field);
  if (match == null) throw const BackupTarException('archive_members');
  return int.parse(match.group(1)!, radix: 8);
}

class _DigestCapture implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}
