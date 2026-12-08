import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// Operator-maintained provider metadata. Discovery returns actual model ids;
/// feature badges are explicitly declared by the operator, never inferred from
/// a provider name or credential. This contains no secret.
final class ProviderCatalogView {
  ProviderCatalogView({
    required List<String> models,
    required List<String> features,
  }) : models = List.unmodifiable(models),
       features = List.unmodifiable(features);

  static const Set<String> knownFeatures = {
    'stream',
    'tool_calls',
    'vision',
    'image_size',
    'emotion',
  };

  final List<String> models;
  final List<String> features;

  Map<String, Object?> toJson() => {'models': models, 'features': features};
}

/// Owner-scoped catalog persistence for a saved provider. Model ids are
/// unordered unique strings; badges are a fixed subset in a stable order.
final class ProviderCatalog {
  ProviderCatalog.forOwner({required String ownerId, required Database db})
    : _ownerId = validateId(ownerId, kind: 'owner'),
      _db = db;

  final String _ownerId;
  final Database _db;
  static const _maxModels = 1000;
  static const _maxFeatureLabels = 5;

  static bool _validModel(String value) =>
      value.isNotEmpty &&
      value.trim() == value &&
      value.length <= 256 &&
      !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(value);

  Future<Result<ProviderCatalogView>> read(String providerId) async {
    final exists = await _db.query(
      'SELECT 1 FROM providers WHERE owner_id = ? AND id = ?',
      [_ownerId, providerId],
    );
    if (exists.isEmpty) {
      return err(FailureCode.notFound, 'Provider not found');
    }
    final rows = await _db.query(
      'SELECT models, features FROM model_provider_catalog '
      'WHERE owner_id = ? AND provider_id = ?',
      [_ownerId, providerId],
    );
    if (rows.isEmpty) {
      return Ok(ProviderCatalogView(models: const [], features: const []));
    }
    try {
      final rawModels = jsonDecode(rows.single['models'] as String);
      final rawFeatures = jsonDecode(rows.single['features'] as String);
      if (rawModels is! List || rawFeatures is! List) {
        return err(FailureCode.internal, 'Provider catalog unavailable');
      }
      final models = <String>[];
      for (final value in rawModels) {
        if (value is! String || !_validModel(value)) {
          return err(FailureCode.internal, 'Provider catalog unavailable');
        }
        models.add(value);
      }
      final features = <String>[];
      for (final value in rawFeatures) {
        if (value is! String ||
            !ProviderCatalogView.knownFeatures.contains(value) ||
            features.contains(value)) {
          return err(FailureCode.internal, 'Provider catalog unavailable');
        }
        features.add(value);
      }
      return Ok(ProviderCatalogView(models: models, features: features));
    } on FormatException {
      return err(FailureCode.internal, 'Provider catalog unavailable');
    }
  }

  Future<Result<ProviderCatalogView>> write(
    String providerId, {
    required List<String> models,
    required List<String> features,
  }) async {
    if (models.length > _maxModels ||
        models.any((value) => !_validModel(value)) ||
        models.toSet().length != models.length) {
      return err(
        FailureCode.invalidArgument,
        'Invalid or duplicate provider models',
      );
    }
    if (features.length > _maxFeatureLabels ||
        features.any(
          (value) => !ProviderCatalogView.knownFeatures.contains(value),
        ) ||
        features.toSet().length != features.length) {
      return err(FailureCode.invalidArgument, 'Invalid provider features');
    }
    final exists = await _db.query(
      'SELECT 1 FROM providers WHERE owner_id = ? AND id = ?',
      [_ownerId, providerId],
    );
    if (exists.isEmpty) {
      return err(FailureCode.notFound, 'Provider not found');
    }
    // Persist a canonical order so responses do not depend on checkbox order.
    final canonicalFeatures = [
      for (final feature in ProviderCatalogView.knownFeatures)
        if (features.contains(feature)) feature,
    ];
    await _db.execute(
      '''
INSERT INTO model_provider_catalog (owner_id, provider_id, models, features)
VALUES (?, ?, ?, ?)
ON CONFLICT(owner_id, provider_id)
DO UPDATE SET models = excluded.models, features = excluded.features
''',
      [_ownerId, providerId, jsonEncode(models), jsonEncode(canonicalFeatures)],
    );
    return Ok(ProviderCatalogView(models: models, features: canonicalFeatures));
  }
}
