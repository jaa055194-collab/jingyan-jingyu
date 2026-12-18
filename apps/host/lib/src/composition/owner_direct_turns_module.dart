/// R3/G4b bound-private-chat write-back HTTP surface.
///
/// `POST   /api/v1/ai-profiles/{aiId}/owner-direct-turns`
/// `GET    /api/v1/ai-profiles/{aiId}/owner-direct-turns?turnKey=...`
/// `GET    /api/v1/ai-profiles/{aiId}/owner-direct-turns/{operationKey}`
///
/// Every route is owner-only and revalidates the live human credential and the
/// active owner-AI grant inside the same SQLite transaction that reads or writes
/// receipts (mirroring G3b `owner-direct-history`). Revocation, transfer, a
/// foreign AI or a non-target conversation is a uniform 404. Bodies are strict
/// JSON; unknown top-level fields and wrong types are 400. Conflict responses
/// use the standard `error: conflict` plus a stable `code` (`conflict` or
/// `artifact_version_conflict`).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/official_session.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../accounts/db_authenticator.dart';
import '../messages/attachments.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import 'owner_direct_turns_service.dart';

/// Composition-root module for the write-back routes.
final class OwnerDirectTurnsModule extends HostModule {
  OwnerDirectTurnsModule(this.service, {this.publisher});

  final OwnerDirectTurnsService service;
  final MessageEventPublisher? publisher;
  late AccountsDomain _accounts;

  static const Set<String> _topLevelFields = {
    'conversationId',
    'sessionId',
    'sessionGeneration',
    'authGeneration',
    'turn',
  };

  /// Same token shape the core write-back contract accepts for turn keys.
  static final RegExp _turnKeyPattern = RegExp(r'^[A-Za-z0-9._:@/\-]{1,160}$');

  @override
  String get name => 'owner_direct_turns';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'social'];

  @override
  Future<void> configure(HostServices services) async {
    _accounts = services.get<AccountsDomain>();
  }

  @override
  void mount(Router router) {
    router.post(Routes.ownerDirectTurns, _post);
    router.get(Routes.ownerDirectTurns, _getTurnReceipts);
    router.get(Routes.ownerDirectTurnReceipt, _getOperationReceipt);
  }

  // ---------------------------------------------------------------------------
  // Handlers
  // ---------------------------------------------------------------------------

  Future<HostResponse> _post(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final aiId = request.pathParams['aiId'] ?? '';
      try {
        validateId(aiId, kind: 'ai_profile');
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      if (request.query.isNotEmpty) {
        return _failure(FailureCode.invalidArgument);
      }
      final rawBody = request.jsonObject();
      if (rawBody.isErr) return _failure(FailureCode.invalidArgument);
      final body = rawBody.value;
      if (body.keys.any((key) => !_topLevelFields.contains(key))) {
        return _failure(FailureCode.invalidArgument);
      }

      final bearerDigest = sha256
          .convert(utf8.encode(caller.bearer))
          .toString();
      final OwnerAiDirectGrant preflight;
      try {
        preflight = await service.database.transaction(
          (tx) => _authorizeInTx(
            tx,
            caller: caller,
            aiId: aiId,
            bearerDigest: bearerDigest,
          ),
        );
      } on OwnerDirectTurnFailure catch (failure) {
        return _failureFor(failure);
      }

      final OfficialWritebackRequest writeback;
      try {
        writeback = OfficialWritebackRequest.fromWireJson(
          body,
          ownerAccountId: caller.accountId,
          aiProfileId: aiId,
          aiAccountId: preflight.aiAccountId,
        );
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      if (writeback.conversationId != preflight.conversationId) {
        return _failure(FailureCode.notFound);
      }

      // Bytes are staged outside the write transaction, after identity and
      // consent were validated. Already-committed artifact operations are
      // skipped so an ACK-lost replay never needs the original upload.
      Map<String, DeliveredAttachment> staged;
      try {
        staged = await service.stageArtifacts(writeback);
      } on OwnerDirectTurnFailure catch (failure) {
        return _failureFor(failure);
      }

      final OwnerDirectTurnCommit commit;
      try {
        commit = await service.database.transaction((tx) async {
          final grant = await _authorizeInTx(
            tx,
            caller: caller,
            aiId: aiId,
            bearerDigest: bearerDigest,
          );
          if (grant.conversationId != writeback.conversationId ||
              grant.aiAccountId != writeback.aiAccountId ||
              grant.ownerAccountId != writeback.ownerAccountId) {
            throw const OwnerDirectTurnFailure(FailureCode.notFound);
          }
          return service.commitInTransaction(
            tx,
            request: writeback,
            grantRevision: grant.revision,
            staged: staged,
          );
        });
      } on OwnerDirectTurnFailure catch (failure) {
        await _discardAll(staged);
        return _failureFor(failure);
      } catch (_) {
        await _discardAll(staged);
        return _failure(FailureCode.internal);
      }

      // The turn is committed. Used blobs now belong to live attachment rows;
      // only the unused staged copies (for operations that were already
      // committed) are removed.
      for (final entry in staged.entries) {
        if (!commit.usedArtifactKeys.contains(entry.key)) {
          await entry.value.discard();
        }
      }
      final eventPublisher = publisher;
      if (eventPublisher != null) {
        for (final message in commit.createdMessages) {
          try {
            eventPublisher.publishMessageEvent(message.toPayload());
          } catch (_) {
            // Canonical rows are durable; real-time delivery is best effort.
          }
        }
      }
      return HostResponse(
        200,
        json: commit.turnReceipt.toJson(),
        headers: const {'cache-control': 'no-store'},
      );
    } on OwnerDirectTurnFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      // Never leak content, ids, paths or provider text through errors.
      return _failure(FailureCode.internal);
    }
  }

  Future<HostResponse> _getTurnReceipts(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final aiId = request.pathParams['aiId'] ?? '';
      try {
        validateId(aiId, kind: 'ai_profile');
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      if (_hasEntityBody(request)) {
        return _failure(FailureCode.invalidArgument);
      }
      if (request.query.keys.any((key) => key != 'turnKey')) {
        return _failure(FailureCode.invalidArgument);
      }
      final turnKey = request.query['turnKey'];
      if (turnKey == null || !_turnKeyPattern.hasMatch(turnKey)) {
        return _failure(FailureCode.invalidArgument);
      }

      final bearerDigest = sha256
          .convert(utf8.encode(caller.bearer))
          .toString();
      final result = await service.database.transaction((tx) async {
        final grant = await _authorizeInTx(
          tx,
          caller: caller,
          aiId: aiId,
          bearerDigest: bearerDigest,
        );
        final receipts = await service.receiptsForTurnInTx(
          tx,
          ownerAccountId: grant.ownerAccountId,
          aiProfileId: grant.aiProfileId,
          conversationId: grant.conversationId,
          turnKey: turnKey,
        );
        return (conversationId: grant.conversationId, receipts: receipts);
      });
      return HostResponse(
        200,
        json: {
          'turnKey': turnKey,
          'conversationId': result.conversationId,
          'receipts': [for (final receipt in result.receipts) receipt.toJson()],
        },
        headers: const {'cache-control': 'no-store'},
      );
    } on OwnerDirectTurnFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  Future<HostResponse> _getOperationReceipt(HostRequest request) async {
    try {
      final caller = await _caller(request);
      if (caller == null) return _failure(FailureCode.unauthenticated);
      final aiId = request.pathParams['aiId'] ?? '';
      try {
        validateId(aiId, kind: 'ai_profile');
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      if (_hasEntityBody(request) || request.query.isNotEmpty) {
        return _failure(FailureCode.invalidArgument);
      }
      final operationKey = request.pathParams['operationKey'] ?? '';
      // Operationally unknown (or structurally impossible) keys are a uniform
      // 404; the stable lookup is scoped to the live owner/AI/conversation.
      if (operationKey.isEmpty || operationKey.length > 160) {
        return _failure(FailureCode.notFound);
      }

      final bearerDigest = sha256
          .convert(utf8.encode(caller.bearer))
          .toString();
      final receipt = await service.database.transaction((tx) async {
        final grant = await _authorizeInTx(
          tx,
          caller: caller,
          aiId: aiId,
          bearerDigest: bearerDigest,
        );
        return service.receiptForOperationInTx(
          tx,
          ownerAccountId: grant.ownerAccountId,
          aiProfileId: grant.aiProfileId,
          conversationId: grant.conversationId,
          operationKey: operationKey,
        );
      });
      if (receipt == null) return _failure(FailureCode.notFound);
      return HostResponse(
        200,
        json: {'receipt': receipt.toJson()},
        headers: const {'cache-control': 'no-store'},
      );
    } on OwnerDirectTurnFailure catch (failure) {
      return _failureFor(failure);
    } catch (_) {
      return _failure(FailureCode.internal);
    }
  }

  // ---------------------------------------------------------------------------
  // Authorization
  // ---------------------------------------------------------------------------

  /// Re-authenticates the bearer and binds it to the pipeline principal. This
  /// is the outer half of the G3b pattern; [_authorizeInTx] rechecks the live
  /// credential and active grant again inside the read/write transaction.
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

  /// Same-transaction live credential + human + active owner-AI grant check.
  Future<OwnerAiDirectGrant> _authorizeInTx(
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
        _accounts.clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    if (credential.length != 1) {
      throw const OwnerDirectTurnFailure(FailureCode.unauthenticated);
    }
    if (credential.single['kind'] != 'human') {
      throw const OwnerDirectTurnFailure(FailureCode.notFound);
    }
    final grant = await OwnerAiDirectConsent.resolveForAiInTx(
      tx,
      ownerAccountId: caller.accountId,
      aiProfileId: aiId,
    );
    if (grant == null) {
      throw const OwnerDirectTurnFailure(FailureCode.notFound);
    }
    return grant;
  }

  bool _hasEntityBody(HostRequest request) {
    final length = request.headers['content-length'];
    return request.body != null ||
        (length != null && int.tryParse(length) != 0) ||
        request.headers.containsKey('transfer-encoding');
  }

  Future<void> _discardAll(Map<String, DeliveredAttachment> staged) async {
    for (final attachment in staged.values) {
      await attachment.discard();
    }
  }

  HostResponse _failure(FailureCode code) =>
      HostResponse.failure(Failure(code, 'Owner direct turn request failed'));

  HostResponse _failureFor(OwnerDirectTurnFailure failure) {
    if (failure.failure == FailureCode.conflict) {
      return HostResponse(
        409,
        json: {
          'error': 'conflict',
          if (failure.code != null) 'code': failure.code,
        },
      );
    }
    return _failure(failure.failure);
  }
}
