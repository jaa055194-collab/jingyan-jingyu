/// The dart:io [VrmFileStore]. See vrm_store.dart for the contract.
library;

import 'dart:convert';
import 'dart:io';

import 'vrm_store.dart';

/// Opens the store in [root]; see [VrmFileStore.open].
Future<VrmFileStore> openVrmFileStore(String root) => _IoVrmFileStore._open(root);

/// Written into each model directory: the JSON of the `models.json` entry that
/// the directory's file belongs to. It is not a model file type, so the viewer
/// never serves it. It tells a replace that reached `models.json` apart from
/// one that was interrupted before it.
const String _stampName = '.import.json';

const Set<String> _indexFields = {'schemaVersion', 'activeModelId', 'models'};

final class _IoVrmFileStore implements VrmFileStore {
  _IoVrmFileStore._(this.root);

  @override
  final String root;

  final Map<String, VrmStoredModel> _models = {};
  String? _activeModelId;
  Future<void> _tail = Future<void>.value();

  String get _indexPath => _join(root, 'models.json');
  String get _modelsPath => _join(root, 'models');
  String _modelPath(String id) => _join(_modelsPath, id);

  static Future<VrmFileStore> _open(String root) async {
    if (!Directory(root).isAbsolute) {
      throw ArgumentError.value(root, 'root', 'must be an absolute path');
    }
    final store = _IoVrmFileStore._(root);
    final index = File(store._indexPath);
    if (await index.exists()) {
      store._readIndex(await index.readAsBytes());
    }
    await Directory(store._modelsPath).create(recursive: true);
    if (await store._collectGarbage()) {
      await store._commit(store._models, store._activeModelId);
    }
    return store;
  }

  @override
  List<VrmStoredModel> get models {
    final ids = _models.keys.toList()..sort();
    return List.unmodifiable([for (final id in ids) _models[id]!]);
  }

  @override
  VrmStoredModel? model(String modelId) => _models[modelId];

  @override
  String? get activeModelId => _activeModelId;

  @override
  String modelFile(String modelId) {
    if (!_models.containsKey(modelId)) {
      throw StateError('unknown model $modelId');
    }
    return _join(_modelPath(modelId), vrmModelFileName);
  }

  Future<T> _run<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _commit(
    Map<String, VrmStoredModel> models,
    String? active,
  ) async {
    final ids = models.keys.toList()..sort();
    await _writeJson(_indexPath, {
      'schemaVersion': 1,
      'activeModelId': active,
      'models': [for (final id in ids) models[id]!.toJson()],
    });
    if (!identical(models, _models)) {
      _models
        ..clear()
        ..addAll(models);
    }
    _activeModelId = active;
  }

  void _readIndex(List<int> bytes) {
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('models.json is not valid UTF-8 JSON');
    }
    if (json is! Map<String, Object?> ||
        json.keys.any((key) => !_indexFields.contains(key)) ||
        json['schemaVersion'] is! int ||
        json['schemaVersion'] != 1) {
      throw const FormatException('models.json is not a VRM model index');
    }
    final rawModels = json['models'];
    if (rawModels is! List<Object?>) {
      throw const FormatException('models.json models must be a list');
    }
    final lowerIds = <String>{};
    for (final raw in rawModels) {
      final entry = VrmStoredModel.fromJson(raw);
      if (!lowerIds.add(entry.id.toLowerCase())) {
        throw FormatException('models.json repeats the model ID ${entry.id}');
      }
      _models[entry.id] = entry;
    }
    final active = json['activeModelId'];
    if (active is String) {
      _activeModelId = active;
    } else if (active != null) {
      throw const FormatException('models.json activeModelId must be a string');
    }
  }

  /// Rolls back or finishes what interrupted operations left, and drops
  /// whatever no longer checks out. Returns whether `models.json` must be
  /// written again.
  Future<bool> _collectGarbage() async {
    await _deleteQuietly(File('$_indexPath.pending'));
    final ids = <String>{};
    await for (final entity in Directory(_modelsPath).list(followLinks: false)) {
      final id = _modelIdOf(_baseName(entity.path));
      if (id != null && entity is Directory) ids.add(id);
    }
    final recovered = <String>{};
    for (final id in ids) {
      if (await _recoverModel(id)) recovered.add(id);
    }
    var dirty = false;
    for (final entry in _models.values.toList()) {
      if (!await File(_join(_modelPath(entry.id), vrmModelFileName)).exists()) {
        _models.remove(entry.id);
        dirty = true;
        await _deleteQuietly(Directory(_modelPath(entry.id)));
      }
    }
    final active = _activeModelId;
    if (active != null && (recovered.contains(active) || !_models.containsKey(active))) {
      _activeModelId = null;
      dirty = true;
    }
    return dirty;
  }

  /// Rolls back or finishes an interrupted import of [id]. It removes
  /// `<id>.pending`, then keeps whichever of `<id>` and `<id>.old` holds the
  /// file of the committed entry; with no entry, it removes both. Returns
  /// whether `<id>.old` was there.
  Future<bool> _recoverModel(String id) async {
    final dir = Directory(_modelPath(id));
    final pending = Directory('${dir.path}.pending');
    final old = Directory('${dir.path}.old');
    final hadOld = await old.exists();
    await _deleteQuietly(pending);
    final entry = _models[id];
    if (entry == null) {
      await _deleteQuietly(old);
      await _deleteQuietly(dir);
    } else if (hadOld) {
      if (await dir.exists() && await _stampMatches(dir.path, entry)) {
        await _deleteQuietly(old);
      } else {
        await _delete(dir);
        await old.rename(dir.path);
      }
    }
    return hadOld;
  }

  static Future<bool> _stampMatches(String dir, VrmStoredModel entry) async {
    try {
      final stamp = await File(_join(dir, _stampName)).readAsBytes();
      return utf8.decode(stamp) == jsonEncode(entry.toJson());
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  @override
  Future<VrmStoredModel> importModel({
    required String modelId,
    required String displayName,
    required List<int> bytes,
    bool replace = false,
    DateTime? importedAt,
  }) => _run(() async {
    if (bytes.isEmpty) {
      throw const FormatException('a VRM model file cannot be empty');
    }
    final entry = VrmStoredModel(
      id: modelId,
      displayName: displayName,
      importedAt: importedAt ?? DateTime.now(),
    );
    final existing = _models[modelId];
    if (existing != null && !replace) {
      throw StateError('model $modelId already exists');
    }
    final lower = modelId.toLowerCase();
    if (_models.keys.any((id) => id != modelId && id.toLowerCase() == lower)) {
      throw StateError('another model ID differs from $modelId only in case');
    }
    final dir = Directory(_modelPath(modelId));
    final pending = Directory('${dir.path}.pending');
    final old = Directory('${dir.path}.old');
    await _recoverModel(modelId);
    if (await pending.exists() ||
        await old.exists() ||
        (existing == null && await dir.exists())) {
      throw StateError('could not remove what an earlier import left');
    }
    try {
      await pending.create(recursive: true);
      await _writeBytes(
        File(_join(pending.path, vrmModelFileName)),
        bytes,
      );
      await _writeBytes(
        File(_join(pending.path, _stampName)),
        utf8.encode(jsonEncode(entry.toJson())),
      );
      if (await dir.exists()) await dir.rename(old.path);
      await pending.rename(dir.path);
      await _commit({
        ..._models,
        modelId: entry,
      }, _activeModelId == modelId ? null : _activeModelId);
    } on Object {
      try {
        await _recoverModel(modelId);
      } on Object {
        // The next open finishes the rollback.
      }
      rethrow;
    }
    await _deleteQuietly(old);
    return entry;
  });

  @override
  Future<void> setActive(String modelId) => _run(() async {
    if (!_models.containsKey(modelId)) {
      throw StateError('unknown model $modelId');
    }
    if (!await File(_join(_modelPath(modelId), vrmModelFileName)).exists()) {
      throw StateError('the file of $modelId is missing');
    }
    if (_activeModelId != modelId) await _commit(_models, modelId);
  });

  @override
  Future<void> clearActive() => _run(() async {
    if (_activeModelId != null) await _commit(_models, null);
  });

  @override
  Future<bool> delete(String modelId) => _run(() async {
    if (!_models.containsKey(modelId)) return false;
    final models = {..._models}..remove(modelId);
    await _commit(models, _activeModelId == modelId ? null : _activeModelId);
    final dir = _modelPath(modelId);
    await _deleteQuietly(Directory('$dir.pending'));
    await _deleteQuietly(Directory(dir));
    await _deleteQuietly(Directory('$dir.old'));
    return true;
  });
}

String _join(String dir, String name) => dir.endsWith(Platform.pathSeparator)
    ? '$dir$name'
    : '$dir${Platform.pathSeparator}$name';

String _baseName(String path) =>
    path.substring(path.lastIndexOf(Platform.isWindows ? RegExp(r'[\\/]') : '/') + 1);

/// The model ID that a `models/` entry named [name] belongs to, or null.
String? _modelIdOf(String name) {
  for (final suffix in const ['.pending', '.old']) {
    if (name.endsWith(suffix)) {
      final id = name.substring(0, name.length - suffix.length);
      return isValidVrmModelId(id) ? id : null;
    }
  }
  return isValidVrmModelId(name) ? name : null;
}

/// Writes [bytes] to [file] and flushes them to the disk.
Future<void> _writeBytes(File file, List<int> bytes) async {
  final out = await file.open(mode: FileMode.writeOnly);
  try {
    await out.writeFrom(bytes);
    await out.flush();
  } finally {
    await out.close();
  }
}

/// Writes [json] to `<path>.pending`, flushes it and renames it to [path].
Future<void> _writeJson(String path, Object? json) async {
  final pending = File('$path.pending');
  await _writeBytes(pending, utf8.encode(jsonEncode(json)));
  await pending.rename(path);
}

/// Deletes [entity] when it exists, a directory with all it holds.
Future<void> _delete(FileSystemEntity entity) async {
  if (await entity.exists()) await entity.delete(recursive: true);
}

/// Like [_delete], but leaves a failure for the next open to retry.
Future<void> _deleteQuietly(FileSystemEntity entity) async {
  try {
    await _delete(entity);
  } on FileSystemException {
    // The next open removes it.
  }
}
