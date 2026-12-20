/// Private temporary generation area for `create_document`.
///
/// One file per `(ownerId, aiProfileId, callKey)` under a host-private root.
/// Nothing here is addressable by another owner and every file is deleted by
/// the pipeline in its `finally` block (also on cancel/revoke); the host may
/// additionally sweep leftovers at startup.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';

/// Filesystem-backed [DocumentTempArea].
final class HostDocumentTempArea implements DocumentTempArea {
  HostDocumentTempArea({required String rootDir}) : _rootDir = rootDir;

  final String _rootDir;

  String _pathFor(String ownerId, String callKey) {
    final digest = sha256.convert(utf8.encode(callKey)).toString();
    return '$_rootDir/$ownerId/$digest.part';
  }

  @override
  Future<DocumentTempFile> open({
    required String ownerId,
    required String aiProfileId,
    required String callKey,
  }) async {
    final file = File(_pathFor(ownerId, callKey));
    await file.parent.create(recursive: true);
    final handle = await file.open(mode: FileMode.write);
    return HostDocumentTempFile._(file, handle);
  }
}

/// One open temp file. Writes are flushed so a later structural read-back and
/// a crash both see complete bytes; [delete] is idempotent and never throws.
final class HostDocumentTempFile implements DocumentTempFile {
  HostDocumentTempFile._(this._file, this._handle);

  final File _file;
  final RandomAccessFile _handle;
  bool _closed = false;

  @override
  String get id => _file.path;

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    await _handle.close();
  }

  @override
  Future<void> write(List<int> chunk) async {
    if (_closed) throw StateError('document temp file already closed');
    await _handle.writeFrom(chunk);
    await _handle.flush();
  }

  @override
  Future<List<int>> readAll() async {
    await _handle.flush();
    return _file.readAsBytes();
  }

  @override
  Future<void> delete() async {
    try {
      await _close();
      if (await _file.exists()) await _file.delete();
    } catch (_) {
      // Best effort: an unreferenced temp file has no reader path and the host
      // startup sweep bounds any leftover.
    }
  }
}
