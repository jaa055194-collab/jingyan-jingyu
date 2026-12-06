import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'binding_params.dart';
import 'provider_registry.dart';

/// Safe persistent configuration; contains no provider credentials.
final class BindingView {
  const BindingView({
    required this.ownerId,
    required this.aiProfileId,
    required this.capability,
    required this.providerId,
    required this.model,
    this.params = BindingParams.empty,
  });
  final String ownerId;
  final AiId aiProfileId;
  final ProviderCapability capability;
  final String providerId;
  final String model;
  final BindingParams params;

  Map<String, Object?> toJson() => {
    'owner_id': ownerId,
    'ai_profile_id': aiProfileId.value,
    'capability': capability.name,
    'provider_id': providerId,
    'model': model,
  };

  /// Binding plus explicit request parameters (used by the binding PUT route).
  Map<String, Object?> toDetailedJson() => {
    ...toJson(),
    'params': params.toJson(),
  };
}

/// Gateway routing input only; credentials must be obtained separately through
/// the owner-scoped registry at invocation time.
final class ResolvedBinding {
  const ResolvedBinding({
    required this.ownerId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.capability,
    required this.providerId,
    required this.model,
    this.params = BindingParams.empty,
  });
  final String ownerId;
  final AiId aiProfileId;
  final AccountId aiAccountId;
  final ProviderCapability capability;
  final String providerId;
  final String model;

  /// Request parameters persisted alongside the binding; never a credential.
  final BindingParams params;

  Map<String, Object?> toJson() => {
    'owner_id': ownerId,
    'ai_profile_id': aiProfileId.value,
    'ai_account_id': aiAccountId.value,
    'capability': capability.name,
    'provider_id': providerId,
    'model': model,
  };
}

/// Owner scope comes from the authenticated principal. Admin has no bypass.
/// This slice stores one binding per capability. Ordered main-chat fallback
/// chains remain unimplemented; chatFast and voice never fall back.
final class BindingMatrix {
  BindingMatrix.forOwner(String ownerId, Database db)
    : _ownerId = validateId(ownerId, kind: 'owner'),
      _db = db;
  final String _ownerId;
  final Database _db;

  Future<Result<T>> _withAi<T>(
    AiId ai,
    Future<Result<T>> Function(Tx tx, AccountId account) operation,
  ) => _db.transaction((tx) async {
    final rows = await tx.query(
      '''
SELECT a.id
FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.kind = 'human' AND owner.disabled = 0
WHERE p.id = ? AND o.operator_id = ?
''',
      [ai.value, _ownerId],
    );
    if (rows.isEmpty) {
      return err<T>(FailureCode.notFound, 'AI identity not found');
    }
    return operation(tx, AccountId.parse(rows.single['id'] as String));
  });

  BindingView _view(Map<String, Object?> row, BindingParams params) =>
      BindingView(
        ownerId: row['owner_id'] as String,
        aiProfileId: AiId.parse(row['ai_profile_id'] as String),
        capability: ProviderCapability.values.byName(
          row['capability'] as String,
        ),
        providerId: row['provider_id'] as String,
        model: row['model'] as String,
        params: params,
      );

  Future<BindingParams> _params(
    Tx tx,
    AiId ai,
    ProviderCapability capability,
  ) async {
    final rows = await tx.query(
      '''
SELECT temperature, top_p, thinking, json_mode, max_tokens, timeout_ms
FROM model_binding_params WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?
''',
      [_ownerId, ai.value, capability.name],
    );
    if (rows.isEmpty) return BindingParams.empty;
    final row = rows.single;
    return BindingParams(
      temperature: row['temperature'] == null
          ? null
          : (row['temperature'] as num).toDouble(),
      topP: row['top_p'] == null ? null : (row['top_p'] as num).toDouble(),
      thinking: row['thinking'] == null ? null : row['thinking'] == 1,
      jsonMode: row['json_mode'] == null ? null : row['json_mode'] == 1,
      maxTokens: row['max_tokens'] as int?,
      timeoutMs: row['timeout_ms'] as int?,
    );
  }

  Future<Result<BindingView>> _get(
    Tx tx,
    AiId ai,
    ProviderCapability capability,
  ) async {
    final rows = await tx.query(
      '''
SELECT owner_id, ai_profile_id, capability, provider_id, model
FROM model_bindings WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?
''',
      [_ownerId, ai.value, capability.name],
    );
    return rows.isEmpty
        ? err(FailureCode.notFound, 'Binding not found')
        : Ok(_view(rows.single, await _params(tx, ai, capability)));
  }

  Future<Result<void>> _providerAvailable(
    Tx tx,
    String providerId,
    ProviderCapability capability,
  ) async {
    // json_each checks exact array members, never substrings (chat != chatFast).
    final rows = await tx.query(
      '''
SELECT enabled, EXISTS (
  SELECT 1 FROM json_each(providers.capabilities) WHERE value = ?
) AS capable
FROM providers WHERE owner_id = ? AND id = ?
''',
      [capability.name, _ownerId, providerId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Provider not found');
    if (rows.single['enabled'] != 1 || rows.single['capable'] != 1) {
      return err(
        FailureCode.modelUnavailable,
        'Provider capability unavailable',
      );
    }
    return const Ok(null);
  }

  Future<void> _writeParams(
    Tx tx,
    AiId ai,
    ProviderCapability capability,
    BindingParams params,
  ) => tx.execute(
    '''
INSERT INTO model_binding_params
(owner_id, ai_profile_id, capability, temperature, top_p, thinking, json_mode, max_tokens, timeout_ms)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(owner_id, ai_profile_id, capability)
DO UPDATE SET temperature = excluded.temperature, top_p = excluded.top_p,
thinking = excluded.thinking, json_mode = excluded.json_mode,
max_tokens = excluded.max_tokens, timeout_ms = excluded.timeout_ms
''',
    [
      _ownerId,
      ai.value,
      capability.name,
      params.temperature,
      params.topP,
      params.thinking == null ? null : (params.thinking! ? 1 : 0),
      params.jsonMode == null ? null : (params.jsonMode! ? 1 : 0),
      params.maxTokens,
      params.timeoutMs,
    ],
  );

  Future<Result<BindingView>> set(
    AiId ai,
    ProviderCapability capability, {
    required String providerId,
    required String model,
    BindingParams? params,
  }) => _withAi(ai, (tx, _) async {
    if (model.trim().isEmpty ||
        model.trim() != model ||
        RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(model)) {
      return err(FailureCode.invalidArgument, 'Invalid model');
    }
    if (params != null && !params.isWithinBounds) {
      return err(FailureCode.invalidArgument, 'Invalid binding parameters');
    }
    final available = await _providerAvailable(tx, providerId, capability);
    if (available case Err<void>(:final failure)) return Err(failure);
    await tx.execute(
      '''
INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
VALUES (?, ?, ?, ?, ?)
ON CONFLICT(owner_id, ai_profile_id, capability)
DO UPDATE SET provider_id = excluded.provider_id, model = excluded.model
''',
      [_ownerId, ai.value, capability.name, providerId, model],
    );
    // A binding without explicit parameters still gets capability defaults, so
    // chat/chatFast never silently run with provider thinking mode enabled.
    await _writeParams(
      tx,
      ai,
      capability,
      BindingParams.resolveFor(capability, params),
    );
    return _get(tx, ai, capability);
  });

  Future<Result<BindingView>> get(AiId ai, ProviderCapability capability) =>
      _withAi(ai, (tx, _) => _get(tx, ai, capability));

  Future<Result<ResolvedBinding>> resolve(
    AiId ai,
    ProviderCapability capability,
  ) => _withAi(ai, (tx, account) async {
    final binding = await _get(tx, ai, capability);
    if (binding case Err<BindingView>(:final failure)) return Err(failure);
    final view = binding.value;
    final available = await _providerAvailable(tx, view.providerId, capability);
    if (available case Err<void>(:final failure)) {
      // A missing referenced provider also means unavailable; never mutate the
      // configuration to recover from provider state changes.
      return err(FailureCode.modelUnavailable, failure.message);
    }
    return Ok(
      ResolvedBinding(
        ownerId: _ownerId,
        aiProfileId: ai,
        aiAccountId: account,
        capability: capability,
        providerId: view.providerId,
        model: view.model,
        params: view.params,
      ),
    );
  });

  /// Idempotent within a currently authorized AI scope.
  Future<Result<void>> clear(
    AiId ai,
    ProviderCapability capability,
  ) => _withAi(ai, (tx, _) async {
    await tx.execute(
      'DELETE FROM model_binding_params WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?',
      [_ownerId, ai.value, capability.name],
    );
    await tx.execute(
      'DELETE FROM model_bindings WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?',
      [_ownerId, ai.value, capability.name],
    );
    if (capability == ProviderCapability.imageGen &&
        (await tx.query(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='image_generation_settings'",
        )).isNotEmpty) {
      // Clearing the binding cannot leave a master switch armed for a future
      // accidental rebind. Partial legacy databases without the table retain
      // their old behavior; full M05 assemblies always include it.
      await tx.execute(
        'UPDATE image_generation_settings SET image_enabled=0 '
        'WHERE owner_id=? AND ai_profile_id=?',
        [_ownerId, ai.value],
      );
    }
    return const Ok(null);
  });

  Future<Result<List<BindingView>>> list(AiId ai) => _withAi(
    ai,
    (tx, _) async => Ok([
      for (final row in await tx.query(
        '''
SELECT owner_id, ai_profile_id, capability, provider_id, model
FROM model_bindings WHERE owner_id = ? AND ai_profile_id = ? ORDER BY capability
''',
        [_ownerId, ai.value],
      ))
        _view(
          row,
          await _params(
            tx,
            ai,
            ProviderCapability.values.byName(row['capability'] as String),
          ),
        ),
    ]),
  );
}
