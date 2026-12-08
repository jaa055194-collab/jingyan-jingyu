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

/// Owner-wide default binding for one capability. It applies only when an AI
/// has no explicit override; it never mutates or replaces that override.
final class AccountDefaultView {
  const AccountDefaultView({
    required this.capability,
    required this.providerId,
    required this.model,
  });
  final ProviderCapability capability;
  final String providerId;
  final String model;

  Map<String, Object?> toJson() => {
    'capability': capability.name,
    'provider_id': providerId,
    'model': model,
  };
}

/// One ordered main-text fallback candidate. It is configuration, not a
/// credential and not a binding replacement.
final class ChatFallbackView {
  const ChatFallbackView({
    required this.position,
    required this.providerId,
    required this.model,
  });
  final int position;
  final String providerId;
  final String model;

  Map<String, Object?> toJson() => {
    'position': position,
    'provider_id': providerId,
    'model': model,
  };
}

final class ChatFallbackInput {
  const ChatFallbackInput({required this.providerId, required this.model});
  final String providerId;
  final String model;
}

/// Resolved chat routing preference. [primary] is the explicit AI binding or
/// the account default. Fallbacks are considered only when the primary
/// provider is unavailable before any provider request is handed off; a
/// mid-flight failure is never retried or silently re-billed.
final class ChatModelPlan {
  ChatModelPlan({
    required this.primary,
    required List<ResolvedBinding> fallbacks,
  }) : fallbacks = List.unmodifiable(fallbacks);

  final ResolvedBinding primary;
  final List<ResolvedBinding> fallbacks;

  List<ResolvedBinding> get candidates =>
      List.unmodifiable([primary, ...fallbacks]);
}

/// Owner scope comes from the authenticated principal. Admin has no bypass.
/// Explicit bindings override account defaults; fallback chains are ordered and
/// apply only to main text chat. chatFast and voice never fall back.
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

  static bool _validModel(String model) =>
      model.isNotEmpty &&
      model.trim() == model &&
      !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(model);

  AccountDefaultView _accountDefault(Map<String, Object?> row) =>
      AccountDefaultView(
        capability: ProviderCapability.values.byName(
          row['capability'] as String,
        ),
        providerId: row['provider_id'] as String,
        model: row['model'] as String,
      );

  ChatFallbackView _chatFallback(Map<String, Object?> row) => ChatFallbackView(
    position: row['position'] as int,
    providerId: row['provider_id'] as String,
    model: row['model'] as String,
  );

  /// All configured account defaults, in stable capability order. Provider
  /// availability is deliberately not applied here: disabled targets stay
  /// visible so the matrix can render "模型不可用" instead of dropping them.
  Future<Result<List<AccountDefaultView>>> accountDefaults() async => Ok([
    for (final row in await _db.query(
      'SELECT capability, provider_id, model FROM model_account_defaults '
      'WHERE owner_id = ? ORDER BY capability',
      [_ownerId],
    ))
      _accountDefault(row),
  ]);

  Future<Result<AccountDefaultView>> setAccountDefault(
    ProviderCapability capability, {
    required String providerId,
    required String model,
  }) => _db.transaction((tx) async {
    if (!_validModel(model)) {
      return err(FailureCode.invalidArgument, 'Invalid model');
    }
    final available = await _providerAvailable(tx, providerId, capability);
    if (available case Err<void>(:final failure)) return Err(failure);
    await tx.execute(
      '''
INSERT INTO model_account_defaults (owner_id, capability, provider_id, model)
VALUES (?, ?, ?, ?)
ON CONFLICT(owner_id, capability)
DO UPDATE SET provider_id = excluded.provider_id, model = excluded.model
''',
      [_ownerId, capability.name, providerId, model],
    );
    return Ok(
      AccountDefaultView(
        capability: capability,
        providerId: providerId,
        model: model,
      ),
    );
  });

  Future<Result<void>> clearAccountDefault(
    ProviderCapability capability,
  ) async {
    await _db.execute(
      'DELETE FROM model_account_defaults WHERE owner_id = ? AND capability = ?',
      [_ownerId, capability.name],
    );
    return const Ok(null);
  }

  /// Explicit binding first, then the account default. Missing means neither is
  /// configured; disabled providers are not replaced here.
  Future<BindingView?> _effectiveView(
    Tx tx,
    AiId ai,
    ProviderCapability capability,
  ) async {
    final explicit = await tx.query(
      '''
SELECT owner_id, ai_profile_id, capability, provider_id, model
FROM model_bindings WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?
''',
      [_ownerId, ai.value, capability.name],
    );
    if (explicit.isNotEmpty) {
      return _view(explicit.single, await _params(tx, ai, capability));
    }
    final defaults = await tx.query(
      'SELECT capability, provider_id, model FROM model_account_defaults '
      'WHERE owner_id = ? AND capability = ?',
      [_ownerId, capability.name],
    );
    if (defaults.isEmpty) return null;
    final row = defaults.single;
    return BindingView(
      ownerId: _ownerId,
      aiProfileId: ai,
      capability: capability,
      providerId: row['provider_id'] as String,
      model: row['model'] as String,
      params: BindingParams.defaultsFor(capability),
    );
  }

  Future<List<ChatFallbackView>> _fallbacks(Tx tx, AiId ai) async => [
    for (final row in await tx.query(
      'SELECT position, provider_id, model FROM model_chat_fallbacks '
      'WHERE owner_id = ? AND ai_profile_id = ? ORDER BY position',
      [_ownerId, ai.value],
    ))
      _chatFallback(row),
  ];

  /// Ordered fallback configuration for the AI's main chat binding.
  Future<Result<List<ChatFallbackView>>> chatFallbacks(AiId ai) =>
      _withAi(ai, (tx, _) async => Ok(await _fallbacks(tx, ai)));

  /// Atomically replaces the chain. Duplicate provider/model pairs are rejected
  /// rather than silently deduplicated. Voice capabilities cannot appear.
  Future<Result<List<ChatFallbackView>>> setChatFallbacks(
    AiId ai,
    List<ChatFallbackInput> chain,
  ) => _withAi(ai, (tx, _) async {
    if (chain.length > 8) {
      return err(
        FailureCode.invalidArgument,
        'At most 8 chat fallbacks are allowed',
      );
    }
    final seen = <String>{};
    for (final entry in chain) {
      if (!_validModel(entry.model)) {
        return err(FailureCode.invalidArgument, 'Invalid fallback model');
      }
      if (!seen.add('${entry.providerId}\u0000${entry.model}')) {
        return err(FailureCode.invalidArgument, 'Duplicate fallback');
      }
      final available = await _providerAvailable(
        tx,
        entry.providerId,
        ProviderCapability.chat,
      );
      if (available case Err<void>(:final failure)) return Err(failure);
    }
    await tx.execute(
      'DELETE FROM model_chat_fallbacks WHERE owner_id = ? AND ai_profile_id = ?',
      [_ownerId, ai.value],
    );
    for (var position = 0; position < chain.length; position++) {
      final entry = chain[position];
      await tx.execute(
        '''
INSERT INTO model_chat_fallbacks
(owner_id, ai_profile_id, position, provider_id, model)
VALUES (?, ?, ?, ?, ?)
''',
        [_ownerId, ai.value, position, entry.providerId, entry.model],
      );
    }
    return Ok(await _fallbacks(tx, ai));
  });

  /// Raw ordered chat preference for the trusted gateway. This intentionally
  /// does not pre-apply provider availability: the gateway can fall back before
  /// handing a request to any provider, while `resolve()` keeps its strict
  /// "provider unavailable" behavior for callers that need one binding.
  Future<Result<ChatModelPlan>> resolveChatPlan(AiId ai) =>
      _withAi(ai, (tx, account) async {
        final primary = await _effectiveView(tx, ai, ProviderCapability.chat);
        if (primary == null) {
          return err(FailureCode.notFound, 'Chat binding not found');
        }
        final rows = await tx.query(
          'SELECT provider_id, model FROM model_chat_fallbacks '
          'WHERE owner_id = ? AND ai_profile_id = ? ORDER BY position',
          [_ownerId, ai.value],
        );
        return Ok(
          ChatModelPlan(
            primary: ResolvedBinding(
              ownerId: _ownerId,
              aiProfileId: ai,
              aiAccountId: account,
              capability: ProviderCapability.chat,
              providerId: primary.providerId,
              model: primary.model,
              params: primary.params,
            ),
            fallbacks: [
              for (final row in rows)
                ResolvedBinding(
                  ownerId: _ownerId,
                  aiProfileId: ai,
                  aiAccountId: account,
                  capability: ProviderCapability.chat,
                  providerId: row['provider_id'] as String,
                  model: row['model'] as String,
                  params: BindingParams.defaultsFor(ProviderCapability.chat),
                ),
            ],
          ),
        );
      });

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
    if (!_validModel(model)) {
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
    final view = await _effectiveView(tx, ai, capability);
    if (view == null) {
      return err(FailureCode.notFound, 'Binding not found');
    }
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
