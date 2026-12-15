import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

/// Content-addressed file cache for friend VRM assets. The file name is the
/// sha256 modelId, so a poisoned path can never alias a different model; the
/// kit's cache additionally re-hashes every byte before it is served.
class FileVrmPublicCacheStore implements VrmPublicCacheStore {
  FileVrmPublicCacheStore(this.root);

  final Directory root;

  File _indexFile() => File.fromUri(root.uri.resolve('index.json'));
  File _modelFile(String modelId) => File.fromUri(root.uri.resolve('$modelId.glb'));
  static int _tempNonce = 0;

  /// 临时文件与最终内容寻址文件同目录，便于用 rename 原子落位。
  File _tempFile(String modelId) => File.fromUri(root.uri.resolve(
        '.${modelId.substring(0, 16)}.${DateTime.now().microsecondsSinceEpoch}.${_tempNonce++}.part',
      ));

  Future<Map<String, CachedVrm>> _readIndex() async {
    final file = _indexFile();
    if (!await file.exists()) return <String, CachedVrm>{};
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, CachedVrm>{};
      final out = <String, CachedVrm>{};
      for (final entry in decoded.entries) {
        out[entry.key] = CachedVrm.fromJson(entry.value);
      }
      return out;
    } on FormatException {
      return <String, CachedVrm>{};
    } on IOException {
      return <String, CachedVrm>{};
    }
  }

  Future<void> _writeIndex(Map<String, CachedVrm> entries) async {
    await root.create(recursive: true);
    await _indexFile().writeAsString(
      jsonEncode({for (final entry in entries.entries) entry.key: entry.value.toJson()}),
      flush: true,
    );
  }

  @override
  Future<List<CachedVrm>> entries() async =>
      List<CachedVrm>.unmodifiable((await _readIndex()).values);

  @override
  Future<Uint8List?> read(String modelId) async {
    final file = _modelFile(modelId);
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  @override
  Future<void> write(CachedVrm entry, Uint8List bytes) async {
    await root.create(recursive: true);
    await _modelFile(entry.modelId).writeAsBytes(bytes, flush: true);
    final entries = await _readIndex();
    entries[entry.modelId] = entry;
    await _writeIndex(entries);
  }

  @override
  Future<void> delete(String modelId) async {
    final file = _modelFile(modelId);
    if (await file.exists()) await file.delete();
    final entries = await _readIndex()..remove(modelId);
    await _writeIndex(entries);
  }

  @override
  Future<VrmPublicCacheWriter> openWrite(String modelId) async {
    await root.create(recursive: true);
    final temp = _tempFile(modelId);
    final sink = temp.openWrite();
    return _FileCacheWriter(this, modelId, temp, sink);
  }

  @override
  Future<Stream<List<int>>?> openRead(String modelId) async {
    final file = _modelFile(modelId);
    if (!await file.exists()) return null;
    return file.openRead();
  }

  /// 把已校验的临时文件落位到 `<modelId>.glb` 并更新索引。
  Future<void> _commitTemp(File temp, CachedVrm entry) async {
    final target = _modelFile(entry.modelId);
    try {
      await temp.rename(target.path);
    } on FileSystemException {
      // Windows 下目标已存在时 rename 失败；内容寻址目标与临时文件摘要一致。
      if (!await target.exists()) rethrow;
      await target.delete();
      await temp.rename(target.path);
    }
    final entries = await _readIndex();
    entries[entry.modelId] = entry;
    await _writeIndex(entries);
  }
}

/// 文件缓存的分块写入句柄：只写临时文件，[commit] 后才原子改名落位。
class _FileCacheWriter implements VrmPublicCacheWriter {
  _FileCacheWriter(this._store, this.modelId, this._temp, this._sink);

  final FileVrmPublicCacheStore _store;
  final String modelId;
  final File _temp;
  final IOSink _sink;
  bool _closed = false;

  @override
  Future<void> add(List<int> chunk) async {
    if (_closed) throw StateError('cache writer closed');
    _sink.add(chunk);
    // 每块等落盘，内存里不积压待写字节。
    await _sink.flush();
  }

  @override
  Future<void> commit(CachedVrm entry) async {
    if (_closed) throw StateError('cache writer closed');
    _closed = true;
    await _sink.flush();
    await _sink.close();
    try {
      await _store._commitTemp(_temp, entry);
    } catch (_) {
      try {
        if (await _temp.exists()) await _temp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<void> abort() async {
    if (_closed) return;
    _closed = true;
    try {
      await _sink.close();
    } catch (_) {}
    try {
      if (await _temp.exists()) await _temp.delete();
    } catch (_) {}
  }
}

/// Account-level public avatar selection (separate from per-device active).
class JsonPublicVrmSelectionStore implements PublicVrmSelectionStore {
  JsonPublicVrmSelectionStore(this.file);

  final File file;

  @override
  Future<PublicVrmSelection?> read() async {
    if (!await file.exists()) return null;
    try {
      return PublicVrmSelection.fromJson(jsonDecode(await file.readAsString()));
    } on FormatException {
      return null;
    } on IOException {
      return null;
    }
  }

  @override
  Future<void> write(PublicVrmSelection? selection) async {
    await file.parent.create(recursive: true);
    if (selection == null) {
      if (await file.exists()) await file.delete();
      return;
    }
    await file.writeAsString(jsonEncode(selection.toJson()), flush: true);
  }
}
