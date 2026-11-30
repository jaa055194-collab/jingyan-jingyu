import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'binding_params.dart';
import 'provider_registry.dart';

/// Safe view of the owner's local-model registration. Never contains a key,
/// weight path or runtime path.
final class LocalModelStatus {
  const LocalModelStatus({
    required this.profile,
    required this.backend,
    required this.configured,
    required this.installed,
    this.model,
    this.displayName,
    this.endpointMasked,
    this.lastChangedAt,
    this.lastChangedBy,
    this.cleared = false,
  });

  /// Internal routing identity; deliberately not serialized.
  final AiId profile;

  /// 'flash' when chatFast is not bound to a local provider, else 'local'.
  final String backend;
  final bool configured;
  final bool installed;
  final String? model;
  final String? displayName;
  final String? endpointMasked;
  final String? lastChangedAt;
  final String? lastChangedBy;

  /// Only set by uninstall: true when no fallback existed and the local binding
  /// was removed (a clear state, never a dangling binding).
  final bool cleared;

  Map<String, Object?> toJson() => {
    'backend': backend,
    'configured': configured,
    'installed': installed,
    'model': model,
    'displayName': displayName,
    'endpointMasked': endpointMasked,
    'lastChangedAt': lastChangedAt,
    'lastChangedBy': lastChangedBy,
  };
}

/// Owner-scoped local OpenAI-compatible provider registration and switching.
///
/// This slice deliberately does **not** bundle or download an inference runtime
/// or weights. The user runs Ollama/llama.cpp (or another OpenAI-compatible
/// server) on 127.0.0.1; this service only records the endpoint port/model and
/// flips the chatFast binding. Switching never edits persona cards or code.
final class LocalModelService {
  LocalModelService.forOwner({
    required String ownerId,
    required Database db,
    required ColumnCipher cipher,
    required Clock clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _db = db,
       _cipher = cipher,
       _clock = clock;

  static const providerName = '本机小模型';
  static const apiKeyPlaceholder = 'local';

  final String _ownerId;
  final Database _db;
  final ColumnCipher _cipher;
  final Clock _clock;
  final Random _random = Random.secure();

  String _aad(String id) => '$_ownerId:$id:api_key';

  Future<AiId?> _profile(Tx tx) async {
    final rows = await tx.query(
      '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.kind = 'human' AND owner.disabled = 0
WHERE o.operator_id = ?
ORDER BY p.id LIMIT 1
''',
      [_ownerId],
    );
    return rows.isEmpty ? null : AiId.parse(rows.single['id'] as String);
  }

  static String endpointFor(int port) => 'http://127.0.0.1:$port/v1';

  static bool _validLabel(String value, {int max = 200}) =>
      value.isNotEmpty &&
      value.trim() == value &&
      value.length <= max &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

  Future<LocalModelStatus> _status(Tx tx, AiId profile) async {
    final configRows = await tx.query(
      '''
SELECT enabled, endpoint_port, model, display_name, installed_at, updated_at
FROM local_model_configs WHERE owner_id = ? AND ai_profile_id = ?
''',
      [_ownerId, profile.value],
    );
    final binding = await tx.query(
      '''
SELECT p.kind FROM model_bindings b
JOIN providers p ON p.owner_id = b.owner_id AND p.id = b.provider_id
WHERE b.owner_id = ? AND b.ai_profile_id = ? AND b.capability = 'chatFast'
''',
      [_ownerId, profile.value],
    );
    var backend = 'flash';
    String? model;
    String? displayName;
    String? endpointMasked;
    var configured = false;
    var installed = false;
    String? lastChangedAt;
    if (configRows.isNotEmpty) {
      configured = true;
      final row = configRows.single;
      final port = row['endpoint_port'] as int;
      model = row['model'] as String;
      displayName = row['display_name'] as String;
      endpointMasked = '127.0.0.1:$port';
      lastChangedAt = row['updated_at'] as String?;
      final provider = await tx.query(
        "SELECT enabled FROM providers WHERE owner_id = ? AND kind = 'local' AND base_url = ? LIMIT 1",
        [_ownerId, endpointFor(port)],
      );
      installed = provider.isNotEmpty && provider.single['enabled'] == 1;
    }
    if (installed && binding.isNotEmpty && binding.single['kind'] == 'local') {
      backend = 'local';
    }
    final audit = await tx.query(
      "SELECT at, actor_id FROM audit_log WHERE target_kind = 'local_model' AND target_id = ? ORDER BY id DESC LIMIT 1",
      [profile.value],
    );
    if (audit.isNotEmpty) {
      lastChangedAt = audit.single['at'] as String? ?? lastChangedAt;
    }
    return LocalModelStatus(
      profile: profile,
      backend: backend,
      configured: configured,
      installed: installed,
      model: model,
      displayName: displayName,
      endpointMasked: endpointMasked,
      lastChangedAt: lastChangedAt,
      lastChangedBy: audit.isEmpty ? null : audit.single['actor_id'] as String?,
    );
  }

  Future<Result<LocalModelStatus>> status() => _db.transaction((tx) async {
    final profile = await _profile(tx);
    if (profile == null) {
      return err(FailureCode.notFound, 'AI identity not found');
    }
    return Ok(await _status(tx, profile));
  });

  Future<void> _writeChatFastParams(Tx tx, AiId profile) async {
    final params = BindingParams.defaultsFor(ProviderCapability.chatFast);
    await tx.execute(
      '''
INSERT INTO model_binding_params
(owner_id, ai_profile_id, capability, temperature, top_p, thinking, json_mode, max_tokens, timeout_ms)
VALUES (?, ?, 'chatFast', ?, ?, ?, ?, ?, ?)
ON CONFLICT(owner_id, ai_profile_id, capability)
DO UPDATE SET temperature = excluded.temperature, top_p = excluded.top_p,
thinking = excluded.thinking, json_mode = excluded.json_mode,
max_tokens = excluded.max_tokens, timeout_ms = excluded.timeout_ms
''',
      [
        _ownerId,
        profile.value,
        params.temperature,
        params.topP,
        params.thinking == null ? null : (params.thinking! ? 1 : 0),
        params.jsonMode == null ? null : (params.jsonMode! ? 1 : 0),
        params.maxTokens,
        params.timeoutMs,
      ],
    );
  }

  Future<void> _bindChatFast(
    Tx tx,
    AiId profile,
    String providerId,
    String model,
  ) async {
    await tx.execute(
      '''
INSERT INTO model_bindings (owner_id, ai_profile_id, capability, provider_id, model)
VALUES (?, ?, 'chatFast', ?, ?)
ON CONFLICT(owner_id, ai_profile_id, capability)
DO UPDATE SET provider_id = excluded.provider_id, model = excluded.model
''',
      [_ownerId, profile.value, providerId, model],
    );
    await _writeChatFastParams(tx, profile);
  }

  Future<Map<String, Object?>?> _config(Tx tx, AiId profile) async {
    final rows = await tx.query(
      'SELECT * FROM local_model_configs WHERE owner_id = ? AND ai_profile_id = ?',
      [_ownerId, profile.value],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> _chatFastBinding(Tx tx, AiId profile) async {
    final rows = await tx.query(
      '''
SELECT b.provider_id, b.model, p.kind FROM model_bindings b
LEFT JOIN providers p ON p.owner_id = b.owner_id AND p.id = b.provider_id
WHERE b.owner_id = ? AND b.ai_profile_id = ? AND b.capability = 'chatFast'
''',
      [_ownerId, profile.value],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<bool> _providerAvailable(
    Tx tx,
    String providerId, {
    String capability = 'chatFast',
  }) async {
    final rows = await tx.query(
      '''
SELECT enabled, EXISTS (
  SELECT 1 FROM json_each(providers.capabilities) WHERE value = ?
) AS capable FROM providers WHERE owner_id = ? AND id = ?
''',
      [capability, _ownerId, providerId],
    );
    return rows.isNotEmpty &&
        rows.single['enabled'] == 1 &&
        rows.single['capable'] == 1;
  }

  Future<Result<LocalModelStatus>> setup({
    required int endpointPort,
    required String model,
    required String displayName,
  }) async {
    if (endpointPort < 1 || endpointPort > 65535) {
      return err(FailureCode.invalidArgument, 'Invalid endpoint port');
    }
    if (!_validLabel(model, max: 256)) {
      return err(FailureCode.invalidArgument, 'Invalid local model name');
    }
    final display = displayName.trim().isEmpty ? model : displayName;
    if (!_validLabel(display, max: 128)) {
      return err(FailureCode.invalidArgument, 'Invalid display name');
    }
    final endpoint = endpointFor(endpointPort);
    if (ProviderRegistry.validateLocalEndpoint(
          endpoint,
          port: endpointPort,
        )
        case Err<Uri>(:final failure)) {
      return Err(failure);
    }
    return _db.transaction((tx) async {
      final profile = await _profile(tx);
      if (profile == null) {
        return err<LocalModelStatus>(
          FailureCode.notFound,
          'AI identity not found',
        );
      }
      final before = await _config(tx, profile);
      final current = await _chatFastBinding(tx, profile);
      String? fallbackProvider;
      String? fallbackModel;
      if (current != null && current['kind'] != 'local') {
        fallbackProvider = current['provider_id'] as String;
        fallbackModel = current['model'] as String;
      } else if (before != null) {
        fallbackProvider = before['fallback_provider_id'] as String?;
        fallbackModel = before['fallback_model'] as String?;
      }
      final now = _clock.now().toUtc().toIso8601String();
      final installedAt = before?['installed_at'] as String? ?? now;
      await tx.execute(
        '''
INSERT INTO local_model_configs
(owner_id, ai_profile_id, enabled, endpoint_port, model, display_name, installed_at,
 fallback_provider_id, fallback_model, updated_at)
VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(owner_id, ai_profile_id) DO UPDATE SET
enabled = 1, endpoint_port = excluded.endpoint_port, model = excluded.model,
display_name = excluded.display_name,
fallback_provider_id = excluded.fallback_provider_id,
fallback_model = excluded.fallback_model, updated_at = excluded.updated_at
''',
        [
          _ownerId,
          profile.value,
          endpointPort,
          model,
          display,
          installedAt,
          fallbackProvider,
          fallbackModel,
          now,
        ],
      );
      final existingProvider = await tx.query(
        "SELECT id FROM providers WHERE owner_id = ? AND kind = 'local' ORDER BY id LIMIT 1",
        [_ownerId],
      );
      final String providerId;
      if (existingProvider.isEmpty) {
        providerId =
            'p_${_clock.now().microsecondsSinceEpoch.toRadixString(16)}_${List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        await tx.execute(
          'INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities, kind) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)',
          [
            _ownerId,
            providerId,
            providerName,
            endpoint,
            _cipher.encrypt(apiKeyPlaceholder, aad: _aad(providerId)),
            '****',
            jsonEncode(['chat', 'chatFast']),
            ProviderKind.local.name,
          ],
        );
      } else {
        providerId = existingProvider.single['id'] as String;
        await tx.execute(
          'UPDATE providers SET name = ?, base_url = ?, enabled = 1, capabilities = ?, kind = ? WHERE owner_id = ? AND id = ?',
          [
            providerName,
            endpoint,
            jsonEncode(['chat', 'chatFast']),
            ProviderKind.local.name,
            _ownerId,
            providerId,
          ],
        );
      }
      await _bindChatFast(tx, profile, providerId, model);
      return Ok(await _status(tx, profile));
    });
  }

  Future<Result<LocalModelStatus>> switchBackend(String backend) async {
    if (backend != 'flash' && backend != 'local') {
      return err(FailureCode.invalidArgument, 'Invalid backend');
    }
    return _db.transaction((tx) async {
      final profile = await _profile(tx);
      if (profile == null) {
        return err<LocalModelStatus>(
          FailureCode.notFound,
          'AI identity not found',
        );
      }
      final config = await _config(tx, profile);
      final current = await _chatFastBinding(tx, profile);
      if (backend == 'local') {
        if (config == null) {
          return err<LocalModelStatus>(
            FailureCode.conflict,
            'Local model is not registered',
          );
        }
        final port = config['endpoint_port'] as int;
        final provider = await tx.query(
          "SELECT id FROM providers WHERE owner_id = ? AND kind = 'local' AND base_url = ? AND enabled = 1 LIMIT 1",
          [_ownerId, endpointFor(port)],
        );
        if (provider.isEmpty) {
          return err<LocalModelStatus>(
            FailureCode.conflict,
            'Local model provider unavailable',
          );
        }
        if (current == null || current['kind'] != 'local') {
          String? fallbackProvider = config['fallback_provider_id'] as String?;
          String? fallbackModel = config['fallback_model'] as String?;
          if (current != null) {
            fallbackProvider = current['provider_id'] as String;
            fallbackModel = current['model'] as String;
          }
          await tx.execute(
            'UPDATE local_model_configs SET fallback_provider_id = ?, fallback_model = ?, updated_at = ? WHERE owner_id = ? AND ai_profile_id = ?',
            [
              fallbackProvider,
              fallbackModel,
              _clock.now().toUtc().toIso8601String(),
              _ownerId,
              profile.value,
            ],
          );
        }
        await _bindChatFast(
          tx,
          profile,
          provider.single['id'] as String,
          config['model'] as String,
        );
        return Ok(await _status(tx, profile));
      }
      // backend == 'flash'
      if (current == null || current['kind'] != 'local') {
        return Ok(await _status(tx, profile));
      }
      final fallbackProvider = config?['fallback_provider_id'] as String?;
      final fallbackModel = config?['fallback_model'] as String?;
      if (fallbackProvider == null ||
          fallbackModel == null ||
          !await _providerAvailable(tx, fallbackProvider)) {
        return err<LocalModelStatus>(
          FailureCode.conflict,
          'No usable fallback binding; uninstall to clear local binding',
        );
      }
      await _bindChatFast(tx, profile, fallbackProvider, fallbackModel);
      return Ok(await _status(tx, profile));
    });
  }

  /// Remove the local registration and providers. Bindings that point at the
  /// local provider are restored to the saved fallback, or deleted when no
  /// usable fallback exists (explicit clear state; never a dangling binding).
  Future<Result<LocalModelStatus>> uninstall() async {
    return _db.transaction((tx) async {
      final profile = await _profile(tx);
      if (profile == null) {
        return err<LocalModelStatus>(
          FailureCode.notFound,
          'AI identity not found',
        );
      }
      final config = await _config(tx, profile);
      final localProviders = await tx.query(
        "SELECT id FROM providers WHERE owner_id = ? AND kind = 'local'",
        [_ownerId],
      );
      final localIds = {for (final row in localProviders) row['id'] as String};
      var cleared = false;
      if (localIds.isNotEmpty) {
        final bindings = await tx.query(
          '''
SELECT ai_profile_id, capability, provider_id, model FROM model_bindings
WHERE owner_id = ? AND provider_id IN (${List.filled(localIds.length, '?').join(',')})
''',
          [_ownerId, ...localIds],
        );
        final fallbackProvider = config?['fallback_provider_id'] as String?;
        final fallbackModel = config?['fallback_model'] as String?;
        final fallbackUsable =
            fallbackProvider != null &&
            fallbackModel != null &&
            await _providerAvailable(tx, fallbackProvider);
        for (final binding in bindings) {
          final capability = binding['capability'] as String;
          final sameProfile = binding['ai_profile_id'] == profile.value;
          if (sameProfile &&
              capability == 'chatFast' &&
              fallbackUsable) {
            await _bindChatFast(tx, profile, fallbackProvider, fallbackModel);
            await tx.execute(
              'UPDATE local_model_configs SET fallback_provider_id = NULL, fallback_model = NULL, updated_at = ? WHERE owner_id = ? AND ai_profile_id = ?',
              [
                _clock.now().toUtc().toIso8601String(),
                _ownerId,
                profile.value,
              ],
            );
            continue;
          }
          await tx.execute(
            'DELETE FROM model_binding_params WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?',
            [_ownerId, binding['ai_profile_id'], capability],
          );
          await tx.execute(
            'DELETE FROM model_bindings WHERE owner_id = ? AND ai_profile_id = ? AND capability = ?',
            [_ownerId, binding['ai_profile_id'], capability],
          );
          if (sameProfile && capability == 'chatFast') cleared = true;
        }
        await tx.execute(
          'DELETE FROM local_model_configs WHERE owner_id = ?',
          [_ownerId],
        );
        await tx.execute(
          "DELETE FROM providers WHERE owner_id = ? AND kind = 'local'",
          [_ownerId],
        );
      } else {
        await tx.execute(
          'DELETE FROM local_model_configs WHERE owner_id = ?',
          [_ownerId],
        );
      }
      final status = await _status(tx, profile);
      return Ok(
        LocalModelStatus(
          profile: status.profile,
          backend: status.backend,
          configured: status.configured,
          installed: status.installed,
          model: status.model,
          displayName: status.displayName,
          endpointMasked: status.endpointMasked,
          lastChangedAt: status.lastChangedAt,
          lastChangedBy: status.lastChangedBy,
          cleared: cleared,
        ),
      );
    });
  }
}
