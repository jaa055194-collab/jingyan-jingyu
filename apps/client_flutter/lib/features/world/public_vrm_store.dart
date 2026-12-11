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
