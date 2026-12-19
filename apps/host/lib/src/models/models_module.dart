import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../accounts/db_authenticator.dart';
import '../references/content_references.dart';
import 'ai_routes.dart';
import 'config_routes.dart';
import 'budget_routes.dart';
import 'usage_routes.dart';
import 'usage_trend_routes.dart';
import 'image_generation.dart';
import 'image_generation_friend_grants.dart';
import 'image_generation_routes.dart';
import 'model_runtime.dart';
import 'openai_chat_adapter.dart';
import 'openai_image_adapter.dart';
import 'local_model_routes.dart';
import 'model_access_routes.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'provider_registry.dart';
import 'provider_model_discovery.dart';

/// Authenticated provider HTTP boundary. The host assembles migrations before
/// requests are accepted; ownership always comes from the current principal.
class ModelsModule extends HostModule {
  ModelsModule({
    required this.db,
    required this.cipher,
    required this.urlGuard,
    required this.clock,
    this.runtime,
    this.providerDiscoveryRequest,
    this.attachments,
    this.imageAdapter,
    this.imageFriendEligibility,
    this.imageFriendConversation,
    this.imageDelivery,
    this.references,
    this.imageUsageRecorderFor,
  });

  final Database db;
  final ColumnCipher cipher;
  final UrlGuard urlGuard;
  final Clock clock;
  final ModelRuntime? runtime;
  final GuardedChatRequest? providerDiscoveryRequest;
  final ImageAttachmentStore? attachments;
  final OpenAiCompatibleImageAdapter? imageAdapter;
  final ImageGenerationFriendEligibility? imageFriendEligibility;
  final ImageGenerationFriendConversationResolver? imageFriendConversation;
  final GeneratedImageDeliveryHandler? imageDelivery;
  final ContentReferenceService? references;

  /// R3/T4 image-generation usage recorder factory (lazy; `usageNotMeteredReason`
  /// when the owner/AI has no complete budget configuration).
  final ImageUsageRecorderFor? imageUsageRecorderFor;
  late AuditLog _audit;
  AccountsDomain? _accounts;

  @override
  String get name => 'models';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    _audit = services.get<AuditLog>();
    _accounts = services.maybeGet<AccountsDomain>();
    final modelRuntime = runtime;
    if (modelRuntime != null) {
      services.provide<ModelRuntime>(modelRuntime, owner: name);
    }
  }

  @override
  void mount(Router router) {
    final accounts = _accounts;
    if (accounts != null) {
      // Register before the generic /model-providers/{providerId} DELETE so the
      // literal /model-providers/local uninstall route wins for that path.
      mountLocalModelRoutes(
        router,
        db: db,
        cipher: cipher,
        clock: clock,
        accounts: accounts,
        audit: _audit,
      );
    }
    router.get(Routes.modelProviders, _list);
    router.post(Routes.modelProviders, _create);
    router.get(Routes.modelProvider, _get);
    router.get(Routes.modelProviderModels, _discoverModels);
    router.put(Routes.modelProvider, _update);
    router.delete(Routes.modelProvider, _delete);
    if (accounts != null) {
      mountAiRoutes(router, accounts: accounts, db: db);
      mountUsageRoutes(router, db: db, clock: clock, accounts: accounts);
      mountUsageTrendRoutes(router, db: db, clock: clock, accounts: accounts);
      mountBudgetRoutes(
        router,
        db: db,
        clock: clock,
        accounts: accounts,
        audit: _audit,
      );
      mountModelConfigRoutes(
        router,
        db: db,
        clock: clock,
        accounts: accounts,
        audit: _audit,
      );
      mountModelAccessRoutes(
        router,
        db: db,
        clock: clock,
        accounts: _ModelAccessAccounts(accounts),
        audit: _audit,
      );
      final imageAttachments = attachments;
      if (imageAttachments != null) {
        mountImageGenerationRoutes(
          router,
          db: db,
          cipher: cipher,
          urlGuard: urlGuard,
          clock: clock,
          attachments: imageAttachments,
          adapter: imageAdapter,
          audit: _audit,
          friendEligibility: imageFriendEligibility,
          friendConversation: imageFriendConversation,
          delivery: imageDelivery,
          references: references,
          usageRecorderFor: imageUsageRecorderFor,
        );
      }
    }
  }

  ProviderRegistry _registry(HostRequest request) => ProviderRegistry.forOwner(
    ownerId: request.principal!.accountId,
    db: db,
    cipher: cipher,
    urlGuard: urlGuard,
    clock: clock,
  );

  HostResponse _bad() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid provider input'),
  );

  Future<HostResponse> _discoverModels(HostRequest request) async {
    final accounts = _accounts;
    final principal = request.principal;
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final current = accounts == null
        ? null
        : await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != principal?.accountId ||
        current.deviceId != principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    final length = request.headers['content-length'];
    if (request.query.isNotEmpty ||
        request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding')) {
      return _bad();
    }
    final providerId = request.pathParams['providerId'] ?? '';
    try {
      validateId(providerId, kind: 'provider');
    } on FormatException {
      return _bad();
    }
    final result = await ProviderModelDiscovery.forOwner(
      ownerId: current.accountId,
      db: db,
      cipher: cipher,
      urlGuard: urlGuard,
      clock: clock,
      request: providerDiscoveryRequest,
    ).discover(providerId);
    if (result.isOk) await _record(request, 'provider.models', providerId);
    return HostResponse.fromResult(
      result,
      (ids) => {
        'models': [
          for (final id in ids) {'id': id},
        ],
      },
    );
  }

  static const _fields = {
    'name',
    'base_url',
    'api_key',
    'capabilities',
    'enabled',
    'kind',
  };

  Map<String, Object?>? _body(HostRequest request, {required bool create}) {
    final body = request.body;
    if (body is! Map<String, Object?> ||
        body.keys.any((key) => !_fields.contains(key))) {
      return null;
    }
    for (final field in ['name', 'base_url', 'api_key']) {
      if ((create || body.containsKey(field)) && body[field] is! String) {
        return null;
      }
    }
    if (body.containsKey('enabled') && body['enabled'] is! bool) return null;
    if (body.containsKey('kind') &&
        !ProviderKind.values.any((kind) => kind.name == body['kind'])) {
      return null;
    }
    if (create || body.containsKey('capabilities')) {
      final capabilities = body['capabilities'];
      if (capabilities is! List ||
          capabilities.any(
            (value) =>
                value is! String ||
                !ProviderCapability.values.any(
                  (capability) => capability.name == value,
                ),
          )) {
        return null;
      }
    }
    return body;
  }

  ProviderKind? _kind(Object? raw) =>
      raw is String ? ProviderKind.values.byName(raw) : null;

  Set<ProviderCapability> _capabilities(Object? raw) => (raw as List)
      .map((value) => ProviderCapability.values.byName(value as String))
      .toSet();

  Future<void> _record(HostRequest request, String action, String id) =>
      _audit.record(
        AuditEntry(
          at: clock.now(),
          actorId: request.principal!.accountId,
          action: action,
          targetKind: 'provider',
          targetId: id,
        ),
      );

  Future<HostResponse> _list(HostRequest request) async =>
      HostResponse.fromResult(
        await _registry(request).list(),
        (providers) => providers.map((provider) => provider.toJson()).toList(),
      );

  Future<HostResponse> _get(HostRequest request) async =>
      HostResponse.fromResult(
        await _registry(request).get(request.pathParams['providerId']!),
        (provider) => provider.toJson(),
      );

  Future<HostResponse> _create(HostRequest request) async {
    final body = _body(request, create: true);
    if (body == null) return _bad();
    final result = await _registry(request).create(
      name: body['name'] as String,
      baseUrl: body['base_url'] as String,
      apiKey: body['api_key'] as String,
      capabilities: _capabilities(body['capabilities']),
      enabled: body['enabled'] as bool? ?? true,
      kind: body.containsKey('kind')
          ? _kind(body['kind']) ?? ProviderKind.cloud
          : ProviderKind.cloud,
    );
    if (result case Ok<ProviderView>(:final value)) {
      await _record(request, 'provider.create', value.id);
    }
    return HostResponse.fromResult(result, (provider) => provider.toJson());
  }

  Future<HostResponse> _update(HostRequest request) async {
    final body = _body(request, create: false);
    if (body == null) return _bad();
    final result = await _registry(request).update(
      request.pathParams['providerId']!,
      name: body['name'] as String?,
      baseUrl: body['base_url'] as String?,
      apiKey: body['api_key'] as String?,
      capabilities: body.containsKey('capabilities')
          ? _capabilities(body['capabilities'])
          : null,
      enabled: body['enabled'] as bool?,
      kind: _kind(body['kind']),
    );
    if (result case Ok<ProviderView>(:final value)) {
      await _record(request, 'provider.update', value.id);
    }
    return HostResponse.fromResult(result, (provider) => provider.toJson());
  }

  Future<HostResponse> _delete(HostRequest request) async {
    final id = request.pathParams['providerId']!;
    final result = await _registry(request).delete(id);
    if (result.isOk) await _record(request, 'provider.delete', id);
    return HostResponse.fromResult(result);
  }
}

/// Keeps the new M05 route file within module boundaries while preserving the
/// same live-bearer recheck used by existing model configuration routes.
final class _ModelAccessAccounts implements ModelAccessAccounts {
  _ModelAccessAccounts(this._accounts);

  final AccountsDomain _accounts;

  @override
  Future<Result<void>> scope(String bearer) async =>
      (await _accounts.scope(bearer)).map((_) {});

  @override
  Future<Principal?> authenticate(String bearer) => _accounts.authenticate(bearer);
}
