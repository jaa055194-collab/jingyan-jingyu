import 'package:jingyu_client_kit/jingyu_client_kit.dart';

/// An in-memory [VrmFileStore] for widget tests: no file IO, so it completes
/// inside the widget-test fake-async zone.
class FakeVrmFileStore implements VrmFileStore {
  final Map<String, VrmStoredModel> _models = {};
  String? _active;

  @override
  String get root => '/fake/vrm';

  @override
  List<VrmStoredModel> get models {
    final ids = _models.keys.toList()..sort();
    return List.unmodifiable([for (final id in ids) _models[id]!]);
  }

  @override
  VrmStoredModel? model(String modelId) => _models[modelId];

  @override
  String? get activeModelId => _active;

  @override
  String modelFile(String modelId) {
    if (!_models.containsKey(modelId)) {
      throw StateError('unknown model $modelId');
    }
    return '$root/models/$modelId/model.vrm';
  }

  @override
  Future<VrmStoredModel> importModel({
    required String modelId,
    required String displayName,
    required List<int> bytes,
    bool replace = false,
    DateTime? importedAt,
  }) async {
    if (bytes.isEmpty) {
      throw const FormatException('a VRM model file cannot be empty');
    }
    if (_models.containsKey(modelId) && !replace) {
      throw StateError('model $modelId already exists');
    }
    final entry = VrmStoredModel(
      id: modelId,
      displayName: displayName,
      importedAt: importedAt ?? DateTime.utc(2026),
    );
    _models[modelId] = entry;
    if (_active == modelId) _active = null;
    return entry;
  }

  @override
  Future<void> setActive(String modelId) async {
    if (!_models.containsKey(modelId)) {
      throw StateError('unknown model $modelId');
    }
    _active = modelId;
  }

  @override
  Future<void> clearActive() async {
    _active = null;
  }

  @override
  Future<bool> delete(String modelId) async {
    final removed = _models.remove(modelId) != null;
    if (removed && _active == modelId) _active = null;
    return removed;
  }
}
