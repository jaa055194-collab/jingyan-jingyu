import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

/// M05 capabilities; chatFast is the chat.fast sub-binding, not a fallback.
enum ProviderCapability {
  chat,
  chatFast,
  vision,
  imageGen,
  tts,
  asr,
  embedding,
}

/// Provider transport class. `cloud` providers must pass the normal strict
/// UrlGuard; `local` providers are the only ones allowed to target a registered
/// loopback port (see [UrlGuard.checkLocalEndpoint] and NFR-05 exception list).
enum ProviderKind { cloud, local }

/// The only provider representation suitable for responses or exports.
final class ProviderView {
  ProviderView({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.keyMask,
    required this.enabled,
    required Set<ProviderCapability> capabilities,
    this.kind = ProviderKind.cloud,
  }) : capabilities = Set.unmodifiable(capabilities);

  final String id;
  final String name;
  final String baseUrl;
  final String keyMask;
  final bool enabled;
  final Set<ProviderCapability> capabilities;
  final ProviderKind kind;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'base_url': baseUrl,
    'key_mask': keyMask,
    'enabled': enabled,
    'capabilities': capabilities.map((c) => c.name).toList(),
    'kind': kind.name,
  };
}

/// Internal gateway input only. Never return this object through an HTTP route,
/// audit, log or export. The gateway must recheck UrlGuard at request time and
/// each redirect; saving a URL does not pin future DNS results.
/// No JSON serializer is provided and diagnostics deliberately omit the key.
final class ProviderGatewayConfig {
  const ProviderGatewayConfig._(
    this.providerId,
    this.baseUrl,
    this.apiKey,
    this.kind,
    this.localPort,
  );
  final String providerId;
  final String baseUrl;
  final String apiKey;
  final ProviderKind kind;

  /// Registered loopback port for local providers; null for cloud providers.
  final int? localPort;

  @override
  String toString() => 'ProviderGatewayConfig(<redacted>)';
}

/// Owner-scoped provider repository only. Model discovery, connection tests,
/// bindings, account defaults and budgets are deferred to later M05 slices.
/// Construct only from the authenticated principal, never an owner in a body.
final class ProviderRegistry {
  ProviderRegistry.forOwner({
    required String ownerId,
    required Database db,
    required ColumnCipher cipher,
    required UrlGuard urlGuard,
    required Clock clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _db = db,
       _cipher = cipher,
       _urlGuard = urlGuard,
       _clock = clock;

  /// Stored for local providers when the caller supplies no key. Local servers
  /// commonly ignore the bearer header; the placeholder is public metadata, not
  /// a secret, and is still encrypted at rest to keep one storage shape.
  static const localApiKeyPlaceholder = 'local';

  final String _ownerId;
  final Database _db;
  final ColumnCipher _cipher;
  final UrlGuard _urlGuard;
  final Clock _clock;
  final Random _random = Random.secure();

  String _aad(String id) => '$_ownerId:$id:api_key';
  String _mask(String key) =>
      key.length <= 4 ? '****' : '****${key.substring(key.length - 4)}';
  bool _validKey(String key) =>
      key.trim().isNotEmpty && !RegExp(r'[\x00-\x20\x7f*•]').hasMatch(key);

  Future<Result<String>> _checkedUrl(String raw) async {
    final checked = await _urlGuard.check(raw);
    if (checked case Err<Uri>(:final failure)) return Err(failure);
    final uri = checked.value;
    if (raw.trim() != raw ||
        RegExp(r'[\x00-\x20\x7f]').hasMatch(raw) ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        // Also reject an explicitly empty userinfo component.
        uri.authority.contains('@')) {
      return err(
        FailureCode.invalidArgument,
        'Base URL must not contain credentials, query or fragment',
      );
    }
    return Ok(raw);
  }

  /// Narrow NFR-05 exception for local providers: only the literal loopback
  /// IPv4 host, an explicit registered port and the canonical `/v1` base path.
  /// It performs no DNS lookup, so it can never be redirected through a name.
  static Result<Uri> validateLocalEndpoint(String raw, {required int port}) {
    if (raw.trim() != raw || RegExp(r'[\x00-\x20\x7f]').hasMatch(raw)) {
      return err(FailureCode.invalidArgument, 'Invalid local endpoint');
    }
    final uri = Uri.tryParse(raw);
    if (uri == null) {
      return err(FailureCode.invalidArgument, 'Invalid local endpoint');
    }
    if (uri.scheme != 'http') {
      return err(FailureCode.forbidden, 'Local model only supports http');
    }
    if (uri.host != '127.0.0.1') {
      return err(FailureCode.forbidden, 'Local model only permits 127.0.0.1');
    }
    if (!uri.hasPort ||
        uri.port != port ||
        port < 1 ||
        port > 65535) {
      return err(FailureCode.invalidArgument, 'Invalid local endpoint port');
    }
    if (uri.userInfo.isNotEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return err(
        FailureCode.invalidArgument,
        'Local endpoint must not contain credentials, query or fragment',
      );
    }
    if (uri.path.replaceFirst(RegExp(r'/+$'), '') != '/v1') {
      return err(FailureCode.invalidArgument, 'Local endpoint must end with /v1');
    }
    return Ok(Uri.parse('http://127.0.0.1:$port/v1'));
  }

  static int? _explicitPort(String raw) {
    final uri = Uri.tryParse(raw);
    return uri != null && uri.hasPort ? uri.port : null;
  }

  Future<bool> _localPortRegistered(int port) async => (await _db.query(
    'SELECT 1 FROM local_model_configs WHERE owner_id = ? AND endpoint_port = ? AND enabled = 1 LIMIT 1',
    [_ownerId, port],
  )).isNotEmpty;

  ProviderView _view(Map<String, Object?> row) => ProviderView(
    id: row['id'] as String,
    name: row['name'] as String,
    baseUrl: row['base_url'] as String,
    keyMask: row['key_mask'] as String,
    enabled: row['enabled'] == 1,
    capabilities: (jsonDecode(row['capabilities'] as String) as List)
        .map((c) => ProviderCapability.values.byName(c as String))
        .toSet(),
    kind: ProviderKind.values.byName((row['kind'] as String?) ?? 'cloud'),
  );

  static const _viewColumns =
      'id, name, base_url, key_mask, enabled, capabilities, kind';

  Future<Result<ProviderView>> create({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<ProviderCapability> capabilities,
    bool enabled = true,
    ProviderKind kind = ProviderKind.cloud,
  }) async {
    if (name.trim().isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid provider name');
    }
    final String storedKey;
    if (kind == ProviderKind.local) {
      if (apiKey.trim().isEmpty) {
        storedKey = localApiKeyPlaceholder;
      } else if (_validKey(apiKey)) {
        storedKey = apiKey;
      } else {
        return err(FailureCode.invalidArgument, 'Invalid provider API key');
      }
    } else {
      if (!_validKey(apiKey)) {
        return err(FailureCode.invalidArgument, 'Invalid provider API key');
      }
      storedKey = apiKey;
    }
    final String url;
    if (kind == ProviderKind.local) {
      final port = _explicitPort(baseUrl);
      if (port == null) {
        return err(FailureCode.invalidArgument, 'Invalid local endpoint port');
      }
      final checked = validateLocalEndpoint(baseUrl, port: port);
      if (checked case Err<Uri>(:final failure)) return Err(failure);
      if (!await _localPortRegistered(port)) {
        return err(
          FailureCode.invalidArgument,
          'Local endpoint port is not registered',
        );
      }
      url = checked.value.toString();
    } else {
      final checked = await _checkedUrl(baseUrl);
      if (checked case Err<String>(:final failure)) return Err(failure);
      url = checked.value;
    }
    final id =
        'p_${_clock.now().microsecondsSinceEpoch.toRadixString(16)}_${List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    final mask = kind == ProviderKind.local
        ? (apiKey.trim().isEmpty ? '****' : _mask(storedKey))
        : _mask(storedKey);
    await _db.execute(
      'INSERT INTO providers (owner_id, id, name, base_url, encrypted_key, key_mask, enabled, capabilities, kind) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        _ownerId,
        id,
        name,
        url,
        _cipher.encrypt(storedKey, aad: _aad(id)),
        mask,
        enabled ? 1 : 0,
        jsonEncode(capabilities.map((c) => c.name).toList()),
        kind.name,
      ],
    );
    return Ok(
      ProviderView(
        id: id,
        name: name,
        baseUrl: url,
        keyMask: mask,
        enabled: enabled,
        capabilities: capabilities,
        kind: kind,
      ),
    );
  }

  Future<Result<ProviderView>> get(String id) async {
    final rows = await _db.query(
      'SELECT $_viewColumns FROM providers WHERE owner_id = ? AND id = ?',
      [_ownerId, id],
    );
    return rows.isEmpty
        ? err(FailureCode.notFound, 'Provider not found')
        : Ok(_view(rows.single));
  }

  Future<Result<List<ProviderView>>> list() async => Ok([
    for (final row in await _db.query(
      'SELECT $_viewColumns FROM providers WHERE owner_id = ? ORDER BY id',
      [_ownerId],
    ))
      _view(row),
  ]);

  /// Omitted key preserves the encrypted column. Masks and empty values are
  /// rejected rather than accidentally overwriting a working credential.
  Future<Result<ProviderView>> update(
    String id, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<ProviderCapability>? capabilities,
    bool? enabled,
    ProviderKind? kind,
  }) async {
    final existing = await get(id);
    if (existing case Err<ProviderView>(:final failure)) return Err(failure);
    if (name != null && name.trim().isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid provider name');
    }
    final targetKind = kind ?? existing.value.kind;
    String? storedKey;
    if (apiKey != null) {
      if (targetKind == ProviderKind.local) {
        if (apiKey.trim().isEmpty) {
          storedKey = localApiKeyPlaceholder;
        } else if (_validKey(apiKey)) {
          storedKey = apiKey;
        } else {
          return err(FailureCode.invalidArgument, 'Invalid provider API key');
        }
      } else {
        if (!_validKey(apiKey)) {
          return err(FailureCode.invalidArgument, 'Invalid provider API key');
        }
        storedKey = apiKey;
      }
    }
    final String url;
    if (targetKind == ProviderKind.local) {
      final raw = baseUrl ?? existing.value.baseUrl;
      final port = _explicitPort(raw);
      if (port == null) {
        return err(FailureCode.invalidArgument, 'Invalid local endpoint port');
      }
      final checked = validateLocalEndpoint(raw, port: port);
      if (checked case Err<Uri>(:final failure)) return Err(failure);
      if (!await _localPortRegistered(port)) {
        return err(
          FailureCode.invalidArgument,
          'Local endpoint port is not registered',
        );
      }
      url = checked.value.toString();
    } else {
      final checked = await _checkedUrl(baseUrl ?? existing.value.baseUrl);
      if (checked case Err<String>(:final failure)) return Err(failure);
      url = checked.value;
    }
    final fields = <String>['base_url = ?'];
    final args = <Object?>[url];
    void set(String column, Object value) {
      fields.add('$column = ?');
      args.add(value);
    }

    if (name != null) set('name', name);
    if (enabled != null) set('enabled', enabled ? 1 : 0);
    if (capabilities != null) {
      set('capabilities', jsonEncode(capabilities.map((c) => c.name).toList()));
    }
    if (kind != null) set('kind', kind.name);
    if (storedKey != null) {
      set('encrypted_key', _cipher.encrypt(storedKey, aad: _aad(id)));
      set(
        'key_mask',
        targetKind == ProviderKind.local && apiKey!.trim().isEmpty
            ? '****'
            : _mask(storedKey),
      );
    }
    final count = await _db.execute(
      'UPDATE providers SET ${fields.join(', ')} WHERE owner_id = ? AND id = ?',
      [...args, _ownerId, id],
    );
    if (count == 0) return err(FailureCode.notFound, 'Provider not found');
    return get(id);
  }

  /// Bound providers cannot be deleted until the caller explicitly unbinds.
  /// Check and deletion share one transaction so binding creation cannot race.
  Future<Result<void>> delete(String id) => _db.transaction((tx) async {
    final present = await tx.query(
      'SELECT id FROM providers WHERE owner_id = ? AND id = ?',
      [_ownerId, id],
    );
    if (present.isEmpty) return err(FailureCode.notFound, 'Provider not found');
    final hasBindings = await tx.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'model_bindings'",
    );
    if (hasBindings.isNotEmpty &&
        (await tx.query(
          'SELECT 1 FROM model_bindings WHERE owner_id = ? AND provider_id = ? LIMIT 1',
          [_ownerId, id],
        )).isNotEmpty) {
      return err(FailureCode.conflict, 'Provider has active bindings');
    }
    await tx.execute('DELETE FROM providers WHERE owner_id = ? AND id = ?', [
      _ownerId,
      id,
    ]);
    return const Ok(null);
  });

  /// Internal owner/provider-limited credential retrieval for a trusted gateway.
  /// No HTTP endpoint exposes this method or its secret-bearing return value.
  Future<Result<ProviderGatewayConfig>> credentialForGateway(
    String providerId,
  ) async {
    final rows = await _db.query(
      'SELECT id, base_url, enabled, encrypted_key, kind FROM providers WHERE owner_id = ? AND id = ?',
      [_ownerId, providerId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Provider not found');
    final row = rows.single;
    if (row['enabled'] != 1) {
      return err(FailureCode.modelUnavailable, 'Provider disabled');
    }
    final kind = ProviderKind.values.byName(
      (row['kind'] as String?) ?? 'cloud',
    );
    final baseUrl = row['base_url'] as String;
    int? localPort;
    if (kind == ProviderKind.local) {
      final port = _explicitPort(baseUrl);
      if (port == null ||
          validateLocalEndpoint(baseUrl, port: port).isErr ||
          !await _localPortRegistered(port)) {
        return err(FailureCode.modelUnavailable, 'Local model unavailable');
      }
      localPort = port;
    }
    final key = _cipher.decrypt(
      row['encrypted_key'] as String,
      aad: _aad(providerId),
    );
    if (key.isErr) {
      return err(FailureCode.internal, 'Provider credential unavailable');
    }
    return Ok(
      ProviderGatewayConfig._(
        providerId,
        baseUrl,
        key.value,
        kind,
        localPort,
      ),
    );
  }
}
