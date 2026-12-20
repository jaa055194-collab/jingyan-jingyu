/// R3/D2 owner-private document card/version read surface.
///
/// `GET /api/v1/ai-profiles/{aiId}/documents`
/// `GET /api/v1/ai-profiles/{aiId}/documents/{artifactId}`
///
/// Read-only. Authentication mirrors G4b's owner-direct-turn routes: the live
/// bearer/device credential plus the active owner-AI grant are revalidated
/// inside the same SQLite transaction that reads the cards. A revoked grant,
/// another human, another AI or an unknown artifact is a uniform 404; no
/// document body ever leaves this route (bytes go through A2 content refs).
library;

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'dart:convert';

import '../accounts/db_authenticator.dart';
import '../documents/document_persistence.dart';
import '../social/owner_ai_direct_consent.dart';

/// Composition-root module for the document library read routes.
final class DocumentModule extends HostModule {
  DocumentModule(this.persistence);

  final HostDocumentPersistence persistence;
  late AccountsDomain _accounts;

  @override
  String get name => 'documents';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'social'];

  @override
  Future<void> configure(HostServices services) async {
    _accounts = services.get<AccountsDomain>();
  }

  @override
  void mount(Router router) {
    router.get(Routes.ownerDocuments, _listCards);
    router.get(Routes.ownerDocument, _readArtifact);
  }

  Future<HostResponse> _listCards(HostRequest request) async {
    final authorized = await _authorize(request);
    if (authorized.failure != null) return authorized.failure!;
    final cards = await persistence.listOwnerCards(
      ownerId: authorized.ownerId,
      aiProfileId: authorized.aiProfileId,
    );
    return HostResponse(
      200,
      json: {'cards': [for (final card in cards) card.toJson()]},
      headers: const {'cache-control': 'no-store'},
    );
  }

  Future<HostResponse> _readArtifact(HostRequest request) async {
    final authorized = await _authorize(request);
    if (authorized.failure != null) return authorized.failure!;
    final artifactId = request.pathParams['artifactId'] ?? '';
    if (artifactId.isEmpty || artifactId.length > 128) {
      return _failure(FailureCode.notFound);
    }
    final card = await persistence.cardFor(
      ownerId: authorized.ownerId,
      aiProfileId: authorized.aiProfileId,
      artifactId: artifactId,
    );
    if (card == null) return _failure(FailureCode.notFound);
    final versions = await persistence.listVersions(
      ownerId: authorized.ownerId,
      aiProfileId: authorized.aiProfileId,
      artifactId: artifactId,
    );
    return HostResponse(
      200,
      json: {
        'card': card.toJson(),
        'versions': [for (final version in versions) _versionJson(version)],
      },
      headers: const {'cache-control': 'no-store'},
    );
  }

  Map<String, Object?> _versionJson(DocumentArtifactVersion version) => {
    'artifactId': version.artifactId,
    'version': version.version,
    'baseVersion': version.baseVersion,
    'format': version.format,
    'name': version.name,
    'mime': version.mime,
    'size': version.size,
    'sha256': version.sha256,
    'previewRef': version.previewRef,
    'delivery': version.delivery,
    'targetConversationId': version.target?.conversationId,
    'createdAtMs': version.createdAtMs,
  };

  // ---------------------------------------------------------------------------
  // Authorization (same-transaction live credential + active owner-AI grant)
  // ---------------------------------------------------------------------------

  Future<({String ownerId, String aiProfileId, HostResponse? failure})>
  _authorize(HostRequest request) async {
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final scope = await _accounts.scope(bearer);
    final current = scope.isOk ? await _accounts.authenticate(bearer) : null;
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return (
        ownerId: '',
        aiProfileId: '',
        failure: _failure(FailureCode.unauthenticated),
      );
    }
    final aiId = request.pathParams['aiId'] ?? '';
    try {
      validateId(aiId, kind: 'ai_profile');
    } on FormatException {
      return (
        ownerId: '',
        aiProfileId: '',
        failure: _failure(FailureCode.invalidArgument),
      );
    }
    if (request.body != null || request.query.isNotEmpty) {
      return (
        ownerId: '',
        aiProfileId: '',
        failure: _failure(FailureCode.invalidArgument),
      );
    }
    final bearerDigest = sha256.convert(utf8.encode(bearer)).toString();
    final granted = await persistence.database.transaction((tx) async {
      final credential = await tx.query(
        '''
SELECT a.kind FROM device d JOIN account a ON a.id=d.account_id
JOIN refresh_token r ON r.device_id=d.id
WHERE d.access_hash=? AND d.id=? AND d.account_id=?
AND d.access_expires>? AND a.disabled=0
''',
        [
          bearerDigest,
          current.deviceId,
          current.accountId,
          _accounts.clock.now().toUtc().millisecondsSinceEpoch,
        ],
      );
      if (credential.length != 1 || credential.single['kind'] != 'human') {
        return false;
      }
      final grant = await OwnerAiDirectConsent.resolveForAiInTx(
        tx,
        ownerAccountId: current.accountId,
        aiProfileId: aiId,
      );
      return grant != null;
    });
    if (!granted) {
      return (
        ownerId: '',
        aiProfileId: '',
        failure: _failure(FailureCode.notFound),
      );
    }
    return (ownerId: current.accountId, aiProfileId: aiId, failure: null);
  }

  HostResponse _failure(FailureCode code) =>
      HostResponse.failure(Failure(code, 'Document request failed'));
}
