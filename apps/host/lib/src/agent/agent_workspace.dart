import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart' as env;

/// Owner association for run roots. Registration never follows a directory link.
final class AgentWorkspaceQuotaBook {
  final _owners = <String, String>{};

  void register(Directory runRoot, String ownerId) {
    _owners[runRoot.absolute.path] = ownerId;
  }

  Iterable<({Directory root, String ownerId})> get entries sync* {
    for (final entry in _owners.entries) {
      yield (root: Directory(entry.key), ownerId: entry.value);
    }
  }
}

final class AgentWorkspaceQuota {
  AgentWorkspaceQuota({
    required this.workspaceRoot,
    required this.runRoot,
    required this.ownerId,
    required this.book,
    this.maxRunBytes = 256 * 1024 * 1024,
    this.maxOwnerBytes = 512 * 1024 * 1024,
    this.maxTotalBytes = 2 * 1024 * 1024 * 1024,
  }) {
    book.register(runRoot, ownerId);
  }

  final Directory workspaceRoot;
  final Directory runRoot;
  final String ownerId;
  final AgentWorkspaceQuotaBook book;
  final int maxRunBytes;
  final int maxOwnerBytes;
  final int maxTotalBytes;

  env.FileError? checkWrite(
    String absoluteTarget,
    int incomingBytes, {
    bool append = false,
  }) {
    final denied = env.FileError(
      env.FileErrorCode.permissionDenied,
      'agent_workspace_quota_exceeded',
      path: absoluteTarget,
    );
    if (incomingBytes < 0 || !_inside(runRoot, absoluteTarget)) {
      return denied;
    }
    // A directory that cannot be measured (permissions, I/O) fails closed for
    // every write, including an overwrite whose old length would otherwise be
    // subtracted from an inflated sentinel total. It is never treated as zero
    // or as exactly the cap, both of which can be made to pass the arithmetic.
    final existing = append ? 0 : _fileBytes(absoluteTarget);
    final runBytes = _directoryBytes(runRoot);
    final ownerBytes = _ownerBytes(ownerId);
    final totalBytes = _directoryBytes(workspaceRoot);
    if (runBytes == null || ownerBytes == null || totalBytes == null) {
      return denied;
    }
    if (runBytes - existing + incomingBytes > maxRunBytes ||
        ownerBytes - existing + incomingBytes > maxOwnerBytes ||
        totalBytes - existing + incomingBytes > maxTotalBytes) {
      return denied;
    }
    return null;
  }

  int? _ownerBytes(String owner) {
    var total = 0;
    for (final entry in book.entries) {
      if (entry.ownerId == owner) {
        final bytes = _directoryBytes(entry.root);
        if (bytes == null) return null;
        total += bytes;
      }
    }
    return total;
  }

  int? _directoryBytes(Directory root) {
    var total = 0;
    try {
      if (!root.existsSync()) return 0;
      for (final entity in root.listSync(recursive: true, followLinks: false)) {
        if (entity is File &&
            entity.statSync().type == FileSystemEntityType.file) {
          try {
            total += entity.lengthSync();
          } on FileSystemException {
            // A concurrently removed file contributes no bytes to this write.
          }
        }
      }
    } on FileSystemException {
      // Any measurement failure (stat, listing or a nested lookup) makes
      // checkWrite deny instead of guessing a size.
      return null;
    }
    return total;
  }

  int _fileBytes(String path) {
    try {
      final file = File(path);
      if (file.statSync().type == FileSystemEntityType.file) {
        return file.lengthSync();
      }
    } on FileSystemException {
      // Missing files are overwrites from zero bytes.
    }
    return 0;
  }

  bool _inside(Directory root, String target) {
    var prefix = root.absolute.path.replaceAll('\\', '/');
    final normalizedTarget = target.replaceAll('\\', '/');
    if (!prefix.endsWith('/')) prefix += '/';
    if (Platform.isWindows) {
      return normalizedTarget.toLowerCase().startsWith(prefix.toLowerCase());
    }
    return normalizedTarget.startsWith(prefix);
  }
}

/// ExecutionEnv decorator that enforces real on-disk quotas before every text
/// or binary write. Read/delete operations remain available at the cap.
final class AgentQuotaExecutionEnv extends env.ForwardingFs {
  AgentQuotaExecutionEnv(super.delegate, {required this.quota});

  final AgentWorkspaceQuota quota;

  Future<env.FileError?> _check(
    String path,
    int incomingBytes, {
    bool append = false,
  }) async {
    final resolved = await delegate.absolutePath(path);
    if (resolved.isErr) return resolved.errorOrNull;
    return quota.checkWrite(
      resolved.valueOrNull!,
      incomingBytes,
      append: append,
    );
  }

  @override
  Future<env.Result<void, env.FileError>> writeFile(
    String path,
    String content,
  ) async {
    final denied = await _check(path, utf8.encode(content).length);
    if (denied != null) return env.Err(denied);
    return super.writeFile(path, content);
  }

  @override
  Future<env.Result<void, env.FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) async {
    final denied = await _check(path, content.length);
    if (denied != null) return env.Err(denied);
    return super.writeBinaryFile(path, content);
  }

  @override
  Future<env.Result<void, env.FileError>> appendFile(
    String path,
    String content,
  ) async {
    final denied = await _check(
      path,
      utf8.encode(content).length,
      append: true,
    );
    if (denied != null) return env.Err(denied);
    return super.appendFile(path, content);
  }
}
