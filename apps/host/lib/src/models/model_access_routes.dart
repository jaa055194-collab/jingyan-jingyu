import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../storage/database.dart';
import 'binding_matrix.dart';
import 'provider_catalog.dart';
import 'provider_registry.dart';

/// Narrow authentication seam so M05 routes do not import M02 directly.
abstract interface class ModelAccessAccounts {
  Future<Result<void>> scope(String bearer);
  Future<Principal?> authenticate(String bearer);
}

/// Authenticated FR-58 configuration surface. Account defaults, the ordered
/// main-text fallback chain and provider catalog metadata are all owner-scoped
/// from the live session; no owner may be supplied in a body.
void mountModelAccessRoutes(
  Router router, {
  required Database db,
  required Clock clock,
  required ModelAccessAccounts accounts,
  required AuditLog audit,
}) {
  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid model access input'),
  );

  Future<HostResponse?> authenticate(HostRequest request) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final session = await accounts.scope(bearer);
    if (session.isErr) return HostResponse.failure(session.failureOrNull!);
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  BindingMatrix matrix(HostRequest request) =>
      BindingMatrix.forOwner(request.principal!.accountId, db);

  ProviderCatalog catalog(HostRequest request) =>
      ProviderCatalog.forOwner(ownerId: request.principal!.accountId, db: db);

  ProviderCapability? readCapability(HostRequest request) {
    final raw = request.pathParams['capability'];
    for (final value in ProviderCapability.values) {
      if (value.name == raw) return value;
    }
    return null;
  }

  AiId? identity(HostRequest request) {
    try {
      return AiId.parse(request.pathParams['aiId'] ?? '');
    } on FormatException {
      return null;
    }
  }

  String? providerId(HostRequest request) {
    final value = request.pathParams['providerId'] ?? '';
    try {
      validateId(value, kind: 'provider');
      return value;
    } on FormatException {
      return null;
    }
  }

  Future<void> record(
    HostRequest request,
    String action, {
    required String targetKind,
    required String targetId,
  }) => audit.record(
    AuditEntry(
      at: clock.now(),
      actorId: request.principal!.accountId,
      action: action,
      targetKind: targetKind,
      targetId: targetId,
    ),
  );

  router.get(Routes.accountModelDefaults, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final result = await matrix(request).accountDefaults();
    return HostResponse.fromResult(
      result,
      (defaults) => {
        'defaults': [for (final value in defaults) value.toJson()],
      },
    );
  });

  router.put(Routes.accountModelDefault, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final selected = readCapability(request);
    if (selected == null) return invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 2 ||
        body.keys.any((key) => !const {'providerId', 'model'}.contains(key))) {
      return invalid();
    }
    final providerId = body['providerId'];
    final model = body['model'];
    if (providerId is! String || model is! String) return invalid();
    try {
      validateId(providerId, kind: 'provider');
    } on FormatException {
      return invalid();
    }
    final result = await matrix(
      request,
    ).setAccountDefault(selected, providerId: providerId, model: model);
    if (result.isOk) {
      await record(
        request,
        'default.set',
        targetKind: 'model_default',
        targetId: selected.name,
      );
    }
    return HostResponse.fromResult(result, (value) => value.toJson());
  });

  router.delete(Routes.accountModelDefault, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final selected = readCapability(request);
    if (selected == null) return invalid();
    final result = await matrix(request).clearAccountDefault(selected);
    if (result.isOk) {
      await record(
        request,
        'default.clear',
        targetKind: 'model_default',
        targetId: selected.name,
      );
    }
    return HostResponse.fromResult(result);
  });

  router.get(Routes.aiChatFallbacks, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final ai = identity(request);
    if (ai == null) return invalid();
    return HostResponse.fromResult(
      await matrix(request).chatFallbacks(ai),
      (fallbacks) => {
        'fallbacks': [for (final value in fallbacks) value.toJson()],
      },
    );
  });

  router.put(Routes.aiChatFallbacks, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final ai = identity(request);
    if (ai == null) return invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 1 ||
        !body.containsKey('fallbacks') ||
        body['fallbacks'] is! List) {
      return invalid();
    }
    final raw = body['fallbacks'] as List;
    if (raw.length > 8) return invalid();
    final chain = <ChatFallbackInput>[];
    for (final entry in raw) {
      if (entry is! Map ||
          entry.length != 2 ||
          entry.keys.any(
            (key) => !const {'providerId', 'model'}.contains(key),
          ) ||
          entry['providerId'] is! String ||
          entry['model'] is! String) {
        return invalid();
      }
      final providerId = entry['providerId'] as String;
      try {
        validateId(providerId, kind: 'provider');
      } on FormatException {
        return invalid();
      }
      chain.add(
        ChatFallbackInput(
          providerId: providerId,
          model: entry['model'] as String,
        ),
      );
    }
    final result = await matrix(request).setChatFallbacks(ai, chain);
    if (result.isOk) {
      await record(
        request,
        'fallback.set',
        targetKind: 'model_fallback',
        targetId: ai.value,
      );
    }
    return HostResponse.fromResult(
      result,
      (fallbacks) => {
        'fallbacks': [for (final value in fallbacks) value.toJson()],
      },
    );
  });

  router.get(Routes.modelProviderCatalog, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final id = providerId(request);
    if (id == null) return invalid();
    return HostResponse.fromResult(
      await catalog(request).read(id),
      (value) => value.toJson(),
    );
  });

  router.put(Routes.modelProviderCatalog, (request) async {
    final failure = await authenticate(request);
    if (failure != null) return failure;
    final id = providerId(request);
    if (id == null) return invalid();
    final body = request.body;
    if (body is! Map ||
        body.length != 2 ||
        !body.containsKey('models') ||
        !body.containsKey('features') ||
        body['models'] is! List ||
        body['features'] is! List ||
        body.keys.any((key) => !const {'models', 'features'}.contains(key))) {
      return invalid();
    }
    final rawModels = body['models'] as List;
    final rawFeatures = body['features'] as List;
    if (rawModels.any((value) => value is! String) ||
        rawFeatures.any((value) => value is! String)) {
      return invalid();
    }
    final result = await catalog(request).write(
      id,
      models: rawModels.cast<String>(),
      features: rawFeatures.cast<String>(),
    );
    if (result.isOk) {
      await record(
        request,
        'catalog.set',
        targetKind: 'provider_catalog',
        targetId: id,
      );
    }
    return HostResponse.fromResult(result, (value) => value.toJson());
  });
}
