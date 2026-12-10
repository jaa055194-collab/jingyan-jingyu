/// Device-local VRM model registry and active-selection state.
///
/// [VrmFileStore] keeps one `*.vrm` file per model in a directory the app
/// passes in. On Android that root is `noBackupFilesDir/vrm`, so the files are
/// never in a backup, never in the APK and never leave the device through this
/// store. The store holds references and display names only; model bytes are
/// the single `model.vrm` under `models/<id>/`.
library;

import 'vrm_file_store_stub.dart'
    if (dart.library.io) 'vrm_file_store_io.dart';

/// The file name every stored model uses inside its directory.
const String vrmModelFileName = 'model.vrm';

/// One model in a [VrmFileStore]: its entry in `models.json`.
final class VrmStoredModel {
  /// Throws [FormatException] for an invalid [id], or for a [displayName] that
  /// is empty after trimming or longer than [maxDisplayNameLength].
  factory VrmStoredModel({
    required String id,
    required String displayName,
    required DateTime importedAt,
  }) {
    if (!isValidVrmModelId(id)) {
      throw FormatException('invalid VRM model ID "$id"');
    }
    final name = displayName.trim();
    if (name.isEmpty || name.length > maxDisplayNameLength) {
      throw const FormatException(
        'displayName must be 1 to $maxDisplayNameLength characters',
      );
    }
    return VrmStoredModel._(id, name, importedAt.toUtc());
  }

  const VrmStoredModel._(this.id, this.displayName, this.importedAt);

  /// Longest [displayName], in UTF-16 code units.
  static const int maxDisplayNameLength = 256;

  /// The model ID, which also names the model directory `models/<id>/`.
  final String id;

  final String displayName;

  /// When the file was imported, in UTC.
  final DateTime importedAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'displayName': displayName,
    'importedAt': importedAt.toIso8601String(),
  };

  /// Parses one `models.json` entry, which must have exactly the fields that
  /// [toJson] writes. Throws [FormatException] otherwise.
  factory VrmStoredModel.fromJson(Object? value) {
    if (value is! Map<String, Object?> ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException(
        'a VRM model entry must have exactly id, displayName and importedAt',
      );
    }
    final id = value['id'];
    final displayName = value['displayName'];
    final importedAt = value['importedAt'];
    if (id is! String || displayName is! String || importedAt is! String) {
      throw const FormatException('VRM model entry fields must be strings');
    }
    final time = DateTime.tryParse(importedAt);
    if (time == null) {
      throw const FormatException('importedAt must be an ISO 8601 time');
    }
    return VrmStoredModel(id: id, displayName: displayName, importedAt: time);
  }

  static const Set<String> _fields = {'id', 'displayName', 'importedAt'};

  @override
  String toString() => 'VrmStoredModel($id)';
}

/// Whether [id] can name a stored VRM model.
///
/// The shape matches the host's `modelId` rule, so the same value can be
/// registered as a reference later; `.pending` and `.old` are refused because
/// the store uses them as directory suffixes.
bool isValidVrmModelId(String id) =>
    _modelId.hasMatch(id) &&
    !id.toLowerCase().endsWith('.pending') &&
    !id.toLowerCase().endsWith('.old');

final RegExp _modelId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');

/// Models and the active selection kept in one directory.
///
/// `models/<id>/model.vrm` holds the file and `models/<id>/.import.json` the
/// entry it belongs to; `models.json` lists the models and the active one.
/// `models.json` is the commit point: [open] removes or rolls back whatever an
/// interrupted operation left before reaching it. Operations run one at a
/// time; the getters read memory, which matches the last commit.
abstract interface class VrmFileStore {
  /// Opens or creates the store in [root], an absolute directory path.
  ///
  /// Throws [ArgumentError] for a relative [root], [FormatException] for an
  /// unreadable `models.json`, before anything is cleaned up, and
  /// [UnsupportedError] where there is no file system.
  static Future<VrmFileStore> open(String root) => openVrmFileStore(root);

  /// The root directory, as passed to [open].
  String get root;

  /// The stored models, sorted by ID.
  List<VrmStoredModel> get models;

  /// The model with exactly [modelId], or null.
  VrmStoredModel? model(String modelId);

  /// The active model, which always has its file on disk, or null.
  String? get activeModelId;

  /// The absolute path of [modelId]'s `model.vrm`. Throws [StateError] for an
  /// unknown model.
  String modelFile(String modelId);

  /// Imports [bytes] as [modelId] and returns its entry.
  ///
  /// The bytes are written to `models/<id>.pending/` and renamed into place;
  /// writing `models.json` commits the import, and a failure before that
  /// leaves the store as it was. Throws [FormatException] for an invalid
  /// argument or empty bytes, and [StateError] when [modelId] exists and
  /// [replace] is false, or when another model's ID differs from it only in
  /// case.
  Future<VrmStoredModel> importModel({
    required String modelId,
    required String displayName,
    required List<int> bytes,
    bool replace = false,
    DateTime? importedAt,
  });

  /// Makes [modelId] active. Throws [StateError] for an unknown model.
  Future<void> setActive(String modelId);

  /// Clears the active selection.
  Future<void> clearActive();

  /// Deletes [modelId] and its file, and clears the active selection when it
  /// was this model. Returns false for an unknown model.
  Future<bool> delete(String modelId);
}
