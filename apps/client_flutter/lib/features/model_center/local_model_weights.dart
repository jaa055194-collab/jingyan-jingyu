import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'local_model_catalog.dart';

typedef WeightStreamFactory = Future<Stream<List<int>>> Function(
  LocalModelSpec spec, {
  int fromByte,
});

typedef WeightFreeSpace = Future<int> Function(Directory root);

class LocalDownloadToken {
  final _cancellation = Completer<void>();

  bool get isCancelled => _cancellation.isCompleted;
  Future<void> get cancelled => _cancellation.future;

  void cancel() {
    if (!_cancellation.isCompleted) _cancellation.complete();
  }

  void _throwIfCancelled() {
    if (isCancelled) throw const WeightInstallCancelledException();
  }
}

class WeightStoreException implements Exception {
  const WeightStoreException(this.message);

  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

class InsufficientWeightSpaceException extends WeightStoreException {
  InsufficientWeightSpaceException({
    required this.requiredBytes,
    required this.availableBytes,
  }) : super(
         'Installing requires $requiredBytes free bytes; '
         'only $availableBytes are available.',
       );

  final int requiredBytes;
  final int availableBytes;
}

class WeightSizeMismatchException extends WeightStoreException {
  WeightSizeMismatchException({
    required this.expectedBytes,
    required this.actualBytes,
  }) : super('Expected $expectedBytes bytes but received $actualBytes.');

  final int expectedBytes;
  final int actualBytes;
}

class WeightChecksumMismatchException extends WeightStoreException {
  WeightChecksumMismatchException({
    required this.expectedSha256,
    required this.actualSha256,
  }) : super('The downloaded GGUF SHA-256 did not match the catalog.');

  final String expectedSha256;
  final String actualSha256;
}

class WeightInstallCancelledException extends WeightStoreException {
  const WeightInstallCancelledException()
    : super('Weight install was cancelled.');
}

class WeightManifestException extends WeightStoreException {
  const WeightManifestException(super.message);
}

class WeightNotInstalledException extends WeightStoreException {
  WeightNotInstalledException(this.id)
    : super('Model $id must be installed before it can be selected.');

  final String id;
}

class WeightState {
  const WeightState({
    required this.spec,
    required this.installed,
    required this.selected,
    required this.file,
  });

  final LocalModelSpec spec;
  final bool installed;
  final bool selected;
  final File? file;
}

class WeightInstallResult {
  const WeightInstallResult({
    required this.file,
    required this.sizeBytes,
    required this.sha256,
  });

  final File file;
  final int sizeBytes;
  final String sha256;
}

class GgufWeightStore {
  GgufWeightStore({
    required this.root,
    required this.fetch,
    required this.freeSpace,
    this.catalog = localModelCatalog,
  });

  static const installReserveBytes = 128 * 1024 * 1024;

  final Directory root;
  final WeightStreamFactory fetch;
  final WeightFreeSpace freeSpace;
  final List<LocalModelSpec> catalog;

  File _weightFile(String id) =>
      File('${root.path}${Platform.pathSeparator}$id.gguf');
  File _partFile(String id) =>
      File('${root.path}${Platform.pathSeparator}$id.gguf.part');
  File _oldFile(String id) =>
      File('${root.path}${Platform.pathSeparator}$id.gguf.old');
  File get _manifestFile =>
      File('${root.path}${Platform.pathSeparator}manifest.json');
  File get _manifestPartFile =>
      File('${root.path}${Platform.pathSeparator}manifest.json.part');
  File get _manifestOldFile =>
      File('${root.path}${Platform.pathSeparator}manifest.json.old');

  Future<WeightInstallResult> install(
    LocalModelSpec spec, {
    void Function(int received, int total)? progress,
    LocalDownloadToken? token,
  }) async {
    validateLocalModelSpec(spec, catalog);
    token?._throwIfCancelled();
    await root.create(recursive: true);

    final requiredBytes = spec.sizeBytes + installReserveBytes;
    final availableBytes = await freeSpace(root);
    if (availableBytes < requiredBytes) {
      throw InsufficientWeightSpaceException(
        requiredBytes: requiredBytes,
        availableBytes: availableBytes,
      );
    }
    token?._throwIfCancelled();

    final partFile = _partFile(spec.id);
    final weightFile = _weightFile(spec.id);
    final oldFile = _oldFile(spec.id);
    await _deleteIfExists(partFile);
    await _deleteIfExists(oldFile);

    RandomAccessFile? output;
    StreamIterator<List<int>>? iterator;
    var outputClosed = false;
    var received = 0;
    final digestSink = _DigestSink();
    final digestInput = sha256.startChunkedConversion(digestSink);

    try {
      output = await partFile.open(mode: FileMode.writeOnly);
      final stream = await _fetchStream(spec, token);
      token?._throwIfCancelled();
      iterator = StreamIterator(stream);

      while (await _moveNext(iterator, token)) {
        token?._throwIfCancelled();
        final chunk = iterator.current;
        if (received + chunk.length > spec.sizeBytes) {
          throw WeightSizeMismatchException(
            expectedBytes: spec.sizeBytes,
            actualBytes: received + chunk.length,
          );
        }
        await output.writeFrom(chunk);
        digestInput.add(chunk);
        received += chunk.length;
        progress?.call(received, spec.sizeBytes);
      }
      token?._throwIfCancelled();
      digestInput.close();
      await output.flush();
      await output.close();
      outputClosed = true;

      if (received != spec.sizeBytes) {
        throw WeightSizeMismatchException(
          expectedBytes: spec.sizeBytes,
          actualBytes: received,
        );
      }
      final actualSha256 = digestSink.digest?.toString();
      if (actualSha256 == null) {
        throw StateError('The SHA-256 sink closed without a digest.');
      }
      if (actualSha256 != spec.sha256) {
        throw WeightChecksumMismatchException(
          expectedSha256: spec.sha256,
          actualSha256: actualSha256,
        );
      }
      token?._throwIfCancelled();

      final manifest = await _readManifest() ?? _Manifest.empty();
      manifest.models[spec.id] = _ManifestEntry(
        fileName: '${spec.id}.gguf',
        sizeBytes: spec.sizeBytes,
        sha256: spec.sha256,
      );
      await _commitWeight(partFile, weightFile, oldFile, manifest);

      return WeightInstallResult(
        file: weightFile,
        sizeBytes: received,
        sha256: actualSha256,
      );
    } catch (_) {
      if (iterator != null) {
        try {
          await iterator.cancel();
        } on Object {
          // Preserve the install failure.
        }
      }
      if (!outputClosed && output != null) {
        try {
          await output.close();
        } on Object {
          // Preserve the install failure.
        }
      }
      await _deleteIfExists(partFile);
      rethrow;
    }
  }

  Future<Stream<List<int>>> _fetchStream(
    LocalModelSpec spec,
    LocalDownloadToken? token,
  ) async {
    final pending = fetch(spec, fromByte: 0);
    if (token == null) return pending;
    final result = await Future.any<Object>([
      pending,
      token.cancelled.then((_) => const _CancelledDownload()),
    ]);
    if (result is _CancelledDownload) {
      unawaited(
        pending.then<void>((stream) async {
          final subscription = stream.listen(null);
          await subscription.cancel();
        }, onError: (Object _) {}),
      );
      throw const WeightInstallCancelledException();
    }
    return result as Stream<List<int>>;
  }

  Future<bool> _moveNext(
    StreamIterator<List<int>> iterator,
    LocalDownloadToken? token,
  ) async {
    token?._throwIfCancelled();
    if (token == null) return iterator.moveNext();
    final result = await Future.any<Object>([
      iterator.moveNext(),
      token.cancelled.then((_) => const _CancelledDownload()),
    ]);
    if (result is _CancelledDownload) {
      throw const WeightInstallCancelledException();
    }
    return result as bool;
  }

  Future<void> _commitWeight(
    File partFile,
    File weightFile,
    File oldFile,
    _Manifest manifest,
  ) async {
    var oldMoved = false;
    var newMoved = false;
    try {
      if (await weightFile.exists()) {
        await weightFile.rename(oldFile.path);
        oldMoved = true;
      }
      await partFile.rename(weightFile.path);
      newMoved = true;
      await _writeManifest(manifest);
    } catch (_) {
      if (newMoved) await _deleteIfExists(weightFile);
      if (oldMoved && await oldFile.exists()) {
        await oldFile.rename(weightFile.path);
      }
      rethrow;
    }
    await _deleteIfExists(oldFile);
  }

  /// Persists the active model after the caller's native canary succeeds.
  Future<void> select(LocalModelSpec spec) async {
    if (!(await state(spec)).installed) {
      throw WeightNotInstalledException(spec.id);
    }
    final manifest = await _readManifest();
    if (manifest == null) throw WeightNotInstalledException(spec.id);
    manifest.selectedModelId = spec.id;
    await _writeManifest(manifest);
  }

  Future<void> clearSelection() async {
    if (!await root.exists()) return;
    final manifest = await _readManifest();
    if (manifest == null) return;
    manifest.selectedModelId = null;
    await _writeManifest(manifest);
  }

  Future<void> remove(String id) async {
    if (!await root.exists()) return;
    final manifest = await _readManifest();
    final weightFile = _weightFile(id);
    final partFile = _partFile(id);
    final oldFile = _oldFile(id);
    await _deleteIfExists(partFile);
    await _deleteIfExists(oldFile);

    var oldMoved = false;
    try {
      if (await weightFile.exists()) {
        await weightFile.rename(oldFile.path);
        oldMoved = true;
      }
      if (manifest != null) {
        manifest.models.remove(id);
        if (manifest.selectedModelId == id) manifest.selectedModelId = null;
        await _writeManifest(manifest);
      }
    } catch (_) {
      if (oldMoved && await oldFile.exists()) {
        await oldFile.rename(weightFile.path);
      }
      rethrow;
    }
    await _deleteIfExists(oldFile);
    await _deleteIfExists(partFile);
  }

  Future<WeightState> state(LocalModelSpec spec) async {
    validateLocalModelSpec(spec, catalog);
    final manifest = await _readManifest();
    final entry = manifest?.models[spec.id];
    final selected = manifest?.selectedModelId == spec.id;
    final candidate = _weightFile(spec.id);
    if (entry == null ||
        entry.sizeBytes != spec.sizeBytes ||
        entry.sha256 != spec.sha256) {
      return WeightState(
        spec: spec,
        installed: false,
        selected: selected,
        file: null,
      );
    }
    try {
      if (!await candidate.exists() ||
          await candidate.length() != spec.sizeBytes) {
        return WeightState(
          spec: spec,
          installed: false,
          selected: selected,
          file: null,
        );
      }
      final actual = await sha256.bind(candidate.openRead()).first;
      if (actual.toString() != entry.sha256) {
        return WeightState(
          spec: spec,
          installed: false,
          selected: selected,
          file: null,
        );
      }
    } on Object {
      return WeightState(
        spec: spec,
        installed: false,
        selected: selected,
        file: null,
      );
    }
    return WeightState(
      spec: spec,
      installed: true,
      selected: selected,
      file: candidate,
    );
  }

  Future<List<WeightState>> states(List<LocalModelSpec> specs) =>
      Future.wait(specs.map(state));

  Future<void> reconcile() async {
    if (!await root.exists()) return;
    final manifestFile = _manifestFile;
    final oldManifest = _manifestOldFile;
    if (!await manifestFile.exists() && await oldManifest.exists()) {
      await oldManifest.rename(manifestFile.path);
    }
    final manifest = await _readManifest();
    if (manifest != null) {
      for (final id in manifest.models.keys) {
        final weight = _weightFile(id);
        final oldWeight = _oldFile(id);
        if (!await weight.exists() && await oldWeight.exists()) {
          await oldWeight.rename(weight.path);
        }
      }
    }
    await for (final entity in root.list(followLinks: false)) {
      if (entity is File &&
          (entity.path.endsWith('.part') || entity.path.endsWith('.old'))) {
        await entity.delete();
      }
    }
    await _readManifest();
  }

  Future<_Manifest?> _readManifest() async {
    final file = _manifestFile;
    if (!await file.exists()) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(await file.readAsString());
    } on FormatException catch (error) {
      throw WeightManifestException('Invalid manifest JSON: ${error.message}');
    }
    return _parseManifest(decoded);
  }

  _Manifest _parseManifest(Object? decoded) {
    if (decoded is! Map<String, Object?> ||
        !_hasExactKeys(decoded, const {
          'version',
          'selectedModelId',
          'models',
        })) {
      throw const WeightManifestException('Invalid manifest root.');
    }
    if (decoded['version'] != 1 || decoded['version'] is! int) {
      throw const WeightManifestException('Unsupported manifest version.');
    }
    final selected = decoded['selectedModelId'];
    final rawModels = decoded['models'];
    if (selected != null && selected is! String) {
      throw const WeightManifestException('Invalid selected model ID.');
    }
    if (rawModels is! Map<String, Object?>) {
      throw const WeightManifestException('Invalid manifest models.');
    }

    final models = <String, _ManifestEntry>{};
    for (final entry in rawModels.entries) {
      final id = entry.key;
      final value = entry.value;
      if (id.isEmpty ||
          value is! Map<String, Object?> ||
          !_hasExactKeys(value, const {'fileName', 'sizeBytes', 'sha256'})) {
        throw const WeightManifestException('Invalid manifest model entry.');
      }
      final fileName = value['fileName'];
      final sizeBytes = value['sizeBytes'];
      final sha256 = value['sha256'];
      if (fileName != '$id.gguf' ||
          sizeBytes is! int ||
          sizeBytes < 0 ||
          sha256 is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
        throw const WeightManifestException('Invalid manifest model metadata.');
      }
      models[id] = _ManifestEntry(
        fileName: fileName as String,
        sizeBytes: sizeBytes,
        sha256: sha256,
      );
    }
    if (selected != null && !models.containsKey(selected)) {
      throw const WeightManifestException('Selected model is not installed.');
    }
    return _Manifest(selectedModelId: selected as String?, models: models);
  }

  Future<void> _writeManifest(_Manifest manifest) async {
    if (manifest.models.isEmpty) {
      if (manifest.selectedModelId != null) {
        throw const WeightManifestException('Empty manifest has a selection.');
      }
      await _deleteManifest();
      return;
    }

    final partFile = _manifestPartFile;
    final oldFile = _manifestOldFile;
    final manifestFile = _manifestFile;
    await _deleteIfExists(partFile);
    await _deleteIfExists(oldFile);
    final output = await partFile.open(mode: FileMode.writeOnly);
    try {
      await output.writeString(jsonEncode(manifest.toJson()));
      await output.flush();
    } finally {
      await output.close();
    }

    var oldMoved = false;
    var newMoved = false;
    try {
      if (await manifestFile.exists()) {
        await manifestFile.rename(oldFile.path);
        oldMoved = true;
      }
      await partFile.rename(manifestFile.path);
      newMoved = true;
    } catch (_) {
      if (newMoved) await _deleteIfExists(manifestFile);
      if (oldMoved && await oldFile.exists()) {
        await oldFile.rename(manifestFile.path);
      }
      await _deleteIfExists(partFile);
      rethrow;
    }
    await _deleteIfExists(oldFile);
  }

  Future<void> _deleteManifest() async {
    final manifestFile = _manifestFile;
    final oldFile = _manifestOldFile;
    await _deleteIfExists(_manifestPartFile);
    await _deleteIfExists(oldFile);
    if (!await manifestFile.exists()) return;
    await manifestFile.rename(oldFile.path);
    try {
      await oldFile.delete();
    } catch (_) {
      if (await oldFile.exists()) await oldFile.rename(manifestFile.path);
      rethrow;
    }
  }

  Future<void> _deleteIfExists(File file) async {
    if (await file.exists()) await file.delete();
  }
}

class _Manifest {
  _Manifest({required this.selectedModelId, required this.models});

  factory _Manifest.empty() => _Manifest(selectedModelId: null, models: {});

  String? selectedModelId;
  final Map<String, _ManifestEntry> models;

  Map<String, Object?> toJson() => {
    'version': 1,
    'selectedModelId': selectedModelId,
    'models': models.map(
      (id, entry) => MapEntry(id, {
        'fileName': entry.fileName,
        'sizeBytes': entry.sizeBytes,
        'sha256': entry.sha256,
      }),
    ),
  };
}

class _ManifestEntry {
  const _ManifestEntry({
    required this.fileName,
    required this.sizeBytes,
    required this.sha256,
  });

  final String fileName;
  final int sizeBytes;
  final String sha256;
}

class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest value) => digest = value;

  @override
  void close() {}
}

class _CancelledDownload {
  const _CancelledDownload();
}

bool _hasExactKeys(Map<String, Object?> map, Set<String> keys) =>
    map.length == keys.length && map.keys.every(keys.contains);
