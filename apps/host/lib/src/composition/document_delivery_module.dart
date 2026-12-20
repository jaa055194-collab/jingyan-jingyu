/// R3/D2 send-to-conversation approval + delivery HTTP surface.
///
/// `POST /api/v1/ai-profiles/{aiId}/documents/{artifactId}/share-approvals`
/// `GET  /api/v1/ai-profiles/{aiId}/documents/{artifactId}/share-approvals/{approvalId}`
/// `POST /api/v1/ai-profiles/{aiId}/documents/{artifactId}/share-approvals/{approvalId}`
/// `POST /api/v1/ai-profiles/{aiId}/documents/{artifactId}/deliveries`
///
/// Owner-only, same-transaction live credential + active owner-AI grant check
/// (mirroring G4b's owner-direct-turn routes). Bodies are strict JSON; unknown
/// fields and wrong types are 400. Conflict responses use the standard
/// `error: conflict` plus a stable `code` (`approval_expired`,
/// `approval_required`, `approval_denied`, `approval_used`, `stale`,
/// `artifact_version_conflict`).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../accounts/db_authenticator.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import 'document_delivery_service.dart';

/// Composition-root module for the delivery approval routes.
final class DocumentDeliveryModule extends HostModule {
  DocumentDeliveryModule(this.service);

  final DocumentDeliveryService service;
  late AccountsDomain _accounts;

  @override
  String get name => 'document_delivery';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'social'];

  @override
  Future<void> configure(HostServices services) async {
    _accounts = services.get<AccountsDomain>();
  }

  @override
  void mount(Router router) {
    router.post(Routes.ownerDocumentShareApprovals, _requestApproval);
    router.get(Routes.ownerDocumentShareApproval, _readApproval);
    router.post(Routes.ownerDocumentShareApproval, _decideApproval);
    router.post(Routes.ownerDocumentDeliveries, _deliver);
  }

  // ---------------------------------------------------------------------------
  // Handlers
  // ---------------------------------------------------------------------------

  Future<HostResponse> _requestApproval(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final ids = _ids(request);
      if (ids == null) return _failure(FailureCode.invalidArgument);
      if (request.query.isNotEmpty) return _failure(FailureCode.invalidArgument);
      final body = request.jsonObject();
      if (body.isErr) return _failure(FailureCode.invalidArgument);
      final json = body.value;
      if (json.keys.any(
            (key) => key != 'version' && key != 'targetConversationId',
          ) ||
          json.length != 2) {
        return _failure(FailureCode.invalidArgument);
      }
      final version = json['version'];
      final target = json['targetConversationId'];
      if (version is! int ||
          version < 1 ||
          target is! String ||
          target.isEmpty ||
          target.length > 128) {
        return _failure(FailureCode.invalidArgument);
      }
      final view = await service.requestApproval(
        authorize: _authorizer(caller, ids.$1),
        artifactId: ids.$2,
        version: version,
        targetConversationId: target,
        nowMs: _nowMs(),
      );
      return _ok(view);
    } on DocumentDeliveryFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  Future<HostResponse> _readApproval(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final ids = _ids(request);
      if (ids == null) return _failure(FailureCode.invalidArgument);
      if (_hasEntityBody(request) || request.query.isNotEmpty) {
        return _failure(FailureCode.invalidArgument);
      }
      final approvalId = request.pathParams['approvalId'] ?? '';
      if (approvalId.isEmpty || approvalId.length > 128) {
        return _failure(FailureCode.notFound);
      }
      final view = await service.readApproval(
        authorize: _authorizer(caller, ids.$1),
        artifactId: ids.$2,
        approvalId: approvalId,
        nowMs: _nowMs(),
      );
      return _ok(view);
    } on DocumentDeliveryFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  Future<HostResponse> _decideApproval(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final ids = _ids(request);
      if (ids == null) return _failure(FailureCode.invalidArgument);
      if (request.query.isNotEmpty) return _failure(FailureCode.invalidArgument);
      final body = request.jsonObject();
      if (body.isErr) return _failure(FailureCode.invalidArgument);
      final json = body.value;
      if (json.keys.any((key) => key != 'decision') || json.length != 1) {
        return _failure(FailureCode.invalidArgument);
      }
      final decision = json['decision'];
      if (decision != 'once' && decision != 'deny') {
        return _failure(FailureCode.invalidArgument);
      }
      final approvalId = request.pathParams['approvalId'] ?? '';
      if (approvalId.isEmpty || approvalId.length > 128) {
        return _failure(FailureCode.notFound);
      }
      final view = await service.decideApproval(
        authorize: _authorizer(caller, ids.$1),
        artifactId: ids.$2,
        approvalId: approvalId,
        decision: decision as String,
        nowMs: _nowMs(),
      );
      return _ok(view);
    } on DocumentDeliveryFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  Future<HostResponse> _deliver(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final ids = _ids(request);
      if (ids == null) return _failure(FailureCode.invalidArgument);
      if (request.query.isNotEmpty) return _failure(FailureCode.invalidArgument);
      final body = request.jsonObject();
      if (body.isErr) return _failure(FailureCode.invalidArgument);
      final json = body.value;
      if (json.keys.any((key) => key != 'approvalId') || json.length != 1) {
        return _failure(FailureCode.invalidArgument);
      }
      final approvalId = json['approvalId'];
      if (approvalId is! String || approvalId.isEmpty || approvalId.length > 128) {
        return _failure(FailureCode.invalidArgument);
      }
      final result = await service.deliver(
        authorize: _authorizer(caller, ids.$1),
        artifactId: ids.$2,
        approvalId: approvalId,
        nowMs: _nowMs(),
      );
      return _ok(result);
    } on DocumentDeliveryFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  // ---------------------------------------------------------------------------
  // Authorization (same-transaction live credential + active owner-AI grant)
  // ---------------------------------------------------------------------------

  int _nowMs() => _accounts.clock.now().toUtc().millisecondsSinceEpoch;

  (String, String)? _ids(HostRequest request) {
    final aiId = request.pathParams['aiId'] ?? '';
    final artifactId = request.pathParams['artifactId'] ?? '';
    try {
      validateId(aiId, kind: 'ai_profile');
    } on FormatException {
      return null;
    }
    if (artifactId.isEmpty || artifactId.length > 128) return null;
    return (aiId, artifactId);
  }

  Future<({String bearer, String accountId, String deviceId})?> _caller(
    HostRequest request,
  ) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final scope = await _accounts.scope(bearer);
    final current = scope.isOk ? await _accounts.authenticate(bearer) : null;
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return null;
    }
    return (
      bearer: bearer,
      accountId: current.accountId,
      deviceId: current.deviceId,
    );
  }

  DocumentDeliveryAuthorizer _authorizer(
    ({String bearer, String accountId, String deviceId}) caller,
    String aiId,
  ) {
    final bearerDigest = sha256.convert(utf8.encode(caller.bearer)).toString();
    return (Tx tx) => _authorizeInTx(
      tx,
      caller: caller,
      aiId: aiId,
      bearerDigest: bearerDigest,
    );
  }

  Future<DocumentDeliveryGrant> _authorizeInTx(
    Tx tx, {
    required ({String bearer, String accountId, String deviceId}) caller,
    required String aiId,
    required String bearerDigest,
  }) async {
    final credential = await tx.query(
      '''
SELECT a.kind FROM device d JOIN account a ON a.id=d.account_id
JOIN refresh_token r ON r.device_id=d.id
WHERE d.access_hash=? AND d.id=? AND d.account_id=?
AND d.access_expires>? AND a.disabled=0
''',
      [
        bearerDigest,
        caller.deviceId,
        caller.accountId,
        _nowMs(),
      ],
    );
    if (credential.length != 1) {
      throw const DocumentDeliveryFailure(FailureCode.unauthenticated);
    }
    if (credential.single['kind'] != 'human') {
      throw const DocumentDeliveryFailure(FailureCode.notFound);
    }
    final grant = await OwnerAiDirectConsent.resolveForAiInTx(
      tx,
      ownerAccountId: caller.accountId,
      aiProfileId: aiId,
    );
    if (grant == null) {
      throw const DocumentDeliveryFailure(FailureCode.notFound);
    }
    return DocumentDeliveryGrant(
      ownerAccountId: grant.ownerAccountId,
      aiProfileId: grant.aiProfileId,
      aiAccountId: grant.aiAccountId,
      grantRevision: grant.revision,
    );
  }

  bool _hasEntityBody(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding');
  }

  HostResponse _ok(Map<String, Object?> json) => HostResponse(
    200,
    json: json,
    headers: const {'cache-control': 'no-store'},
  );

  HostResponse _failure(FailureCode code) =>
      HostResponse.failure(Failure(code, 'Document delivery request failed'));

  HostResponse _failureFor(DocumentDeliveryFailure failure) {
    if (failure.failure == FailureCode.conflict) {
      return HostResponse(
        409,
        json: {
          'error': 'conflict',
          if (failure.code != null) 'code': failure.code,
        },
        headers: const {'cache-control': 'no-store'},
      );
    }
    return HostResponse.failure(
      Failure(failure.failure, 'Document delivery request failed'),
    );
  }
}
