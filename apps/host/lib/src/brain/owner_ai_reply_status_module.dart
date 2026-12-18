import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../accounts/db_authenticator.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import 'owner_direct_history.dart';
import 'owner_reply_attempts.dart';

/// Original human's metadata history, not model-dispatch permission.
///
/// A durable consent tag supplies historical profile/account identity even after
/// revoke, transfer, profile deletion or remap. No source body, prompt or provider
/// credential is selected. `notAttempted` means only no matching ledger row; it
/// does not assert observer eligibility or promise a generated reply.
///
/// When a [OwnerDirectHistory] is injected, this module also serves the
/// read-only G3b full-history page `GET /ai-profiles/{aiId}/owner-direct-history`.
/// That page is owner-only, requires a live credential in the same transaction
/// and an active owner-AI consent grant (revoked/blocked/foreign history is a
/// uniform 404), and never creates a DSH session or changes consent.
class OwnerAiReplyStatusModule extends HostModule {
  OwnerAiReplyStatusModule({
    required this.database,
    OwnerDirectHistory? directHistory,
  }) : _directHistory = directHistory;
  final Database database;
  final OwnerDirectHistory? _directHistory;
  late AccountsDomain _accounts;
  static const _ledger = OwnerReplyAttempts();
  static final _seqPattern = RegExp(r'^(0|[1-9][0-9]{0,17})$');

  @override
  String get name => 'owner_ai_reply_status';
  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'social'];
  @override
  Future<void> configure(HostServices services) async {
    _accounts = services.get<AccountsDomain>();
  }

  @override
  void mount(Router router) {
    router.get(Routes.ownerAiReplyStatus, _get);
    final history = _directHistory;
    if (history != null) {
      router.get(
        Routes.ownerDirectHistory,
        (request) => _getDirectHistory(request, history),
      );
    }
  }

  /// Read-only full-history page for the current human's own AI direct chat.
  ///
  /// Owner-only and fail-closed: a live human credential is rechecked in this
  /// transaction (not the gate's snapshot), and an active owner-AI consent
  /// grant must still resolve (enabled, live AI/operator/owner, unblocked).
  /// Revoked/blocked/foreign history is a uniform 404 so this route can never
  /// seed a session after revocation. Body, unknown query keys, malformed
  /// bounds and out-of-range limits are 400. No mutation, audit or dispatch.
  Future<HostResponse> _getDirectHistory(
    HostRequest request,
    OwnerDirectHistory history,
  ) async {
    try {
      final header = request.headers['authorization'] ?? '';
      final bearer = header.startsWith('Bearer ')
          ? header.substring(7).trim()
          : '';
      final scope = await _accounts.scope(bearer);
      final current = scope.isOk ? await _accounts.authenticate(bearer) : null;
      if (current == null ||
          current.accountId != request.principal?.accountId ||
          current.deviceId != request.principal?.deviceId) {
        return _failure(FailureCode.unauthenticated);
      }
      final aiId = request.pathParams['aiId'] ?? '';
      try {
        validateId(aiId, kind: 'ai_profile');
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      final length = request.headers['content-length'];
      if (request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding') ||
          request.query.keys.any(
            (key) => key != 'beforeSeq' &&
                key != 'cutoffSeq' &&
                key != 'limit',
          )) {
        return _failure(FailureCode.invalidArgument);
      }
      int? beforeSeq;
      int? cutoffSeq;
      var limit = 50;
      final rawBefore = request.query['beforeSeq'];
      final rawCutoff = request.query['cutoffSeq'];
      final rawLimit = request.query['limit'];
      if (rawBefore != null) {
        if (!_seqPattern.hasMatch(rawBefore)) {
          return _failure(FailureCode.invalidArgument);
        }
        beforeSeq = int.tryParse(rawBefore);
        if (beforeSeq == null) return _failure(FailureCode.invalidArgument);
      }
      if (rawCutoff != null) {
        if (!_seqPattern.hasMatch(rawCutoff)) {
          return _failure(FailureCode.invalidArgument);
        }
        cutoffSeq = int.tryParse(rawCutoff);
        if (cutoffSeq == null) return _failure(FailureCode.invalidArgument);
      }
      if (rawLimit != null) {
        if (!_seqPattern.hasMatch(rawLimit)) {
          return _failure(FailureCode.invalidArgument);
        }
        final parsed = int.tryParse(rawLimit);
        if (parsed == null || parsed < 1 || parsed > 100) {
          return _failure(FailureCode.invalidArgument);
        }
        limit = parsed;
      }
      final digest = sha256.convert(utf8.encode(bearer)).toString();
      return await database.transaction((tx) async {
        // Same-Tx live credential recheck closes auth-to-read revocation gaps.
        final credential = await tx.query(
          '''
SELECT a.kind FROM device d JOIN account a ON a.id=d.account_id
JOIN refresh_token r ON r.device_id=d.id
WHERE d.access_hash=? AND d.id=? AND d.account_id=?
AND d.access_expires>? AND a.disabled=0
''',
          [
            digest,
            current.deviceId,
            current.accountId,
            _accounts.clock.now().toUtc().millisecondsSinceEpoch,
          ],
        );
        if (credential.length != 1) {
          return _failure(FailureCode.unauthenticated);
        }
        if (credential.single['kind'] != 'human') {
          return _failure(FailureCode.notFound);
        }
        final grant = await OwnerAiDirectConsent.resolveForAiInTx(
          tx,
          ownerAccountId: current.accountId,
          aiProfileId: aiId,
        );
        if (grant == null) return _failure(FailureCode.notFound);
        final profile = await tx.query(
          '''
SELECT a.display_name AS name FROM ai_profile p
JOIN account a ON a.id=p.account_id
WHERE p.id=?
''',
          [aiId],
        );
        if (profile.length != 1) return _failure(FailureCode.notFound);
        final headRows = await tx.query(
          'SELECT seq FROM message_heads WHERE conversation_id=?',
          [grant.conversationId],
        );
        final headSeq = headRows.isEmpty ? 0 : headRows.single['seq']! as int;
        // Inclusive snapshot upper bound. Without an explicit cutoff the
        // snapshot is the live head seq; page 1 returns snapshotSeq = headSeq
        // and later pages pass that snapshotSeq back as cutoffSeq (inclusive)
        // so a frozen snapshot echoes the same snapshotSeq. The client core
        // selection derives its exclusive source cutoff as snapshotSeq + 1.
        final effectiveCutoff = cutoffSeq ?? headSeq;
        final snapshotSeq = effectiveCutoff;
        final revisionRows = await tx.query(
          'SELECT revision FROM conversation_revisions WHERE conversation_id=?',
          [grant.conversationId],
        );
        final conversationRevision =
            revisionRows.isEmpty ? 0 : revisionRows.single['revision']! as int;
        final page = await history.loadPageInTx(
          tx,
          ownerAccountId: current.accountId,
          aiProfileId: aiId,
          aiAccountId: grant.aiAccountId,
          conversationId: grant.conversationId,
          beforeSeq: beforeSeq,
          cutoffSeq: effectiveCutoff,
          limit: limit,
        );
        return HostResponse(
          200,
          json: {
            'ownerAccountId': current.accountId,
            'aiProfileId': aiId,
            'aiAccountId': grant.aiAccountId,
            'aiDisplayName': profile.single['name'],
            'conversationId': grant.conversationId,
            'grantRevision': grant.revision,
            'snapshotSeq': snapshotSeq,
            'conversationRevision': conversationRevision,
            'firstVisibleSeq': 1,
            'hasMore': page.hasMore,
            if (page.nextBeforeSeq != null) 'nextBeforeSeq': page.nextBeforeSeq,
            'turns': [for (final turn in page.turns) turn.toJson()],
          },
          headers: const {'cache-control': 'no-store'},
        );
      });
    } catch (_) {
      // Never leak content, ids, paths or provider text through errors.
      return _failure(FailureCode.internal);
    }
  }

  HostResponse _failure(FailureCode code) =>
      HostResponse.failure(Failure(code, 'Reply status unavailable'));

  Future<HostResponse> _get(HostRequest request) async {
    try {
      final header = request.headers['authorization'] ?? '';
      final bearer = header.startsWith('Bearer ')
          ? header.substring(7).trim()
          : '';
      final scope = await _accounts.scope(bearer);
      final current = scope.isOk ? await _accounts.authenticate(bearer) : null;
      if (current == null ||
          current.accountId != request.principal?.accountId ||
          current.deviceId != request.principal?.deviceId) {
        return _failure(FailureCode.unauthenticated);
      }
      final length = request.headers['content-length'];
      if (request.query.isNotEmpty ||
          request.body != null ||
          (length != null && int.tryParse(length) != 0) ||
          request.headers.containsKey('transfer-encoding')) {
        return _failure(FailureCode.invalidArgument);
      }
      final conversation = request.pathParams['conversationId'] ?? '';
      final source = request.pathParams['messageId'] ?? '';
      try {
        validateId(conversation, kind: 'conversation');
        validateId(source, kind: 'source message');
      } on FormatException {
        return _failure(FailureCode.invalidArgument);
      }
      final digest = sha256.convert(utf8.encode(bearer)).toString();
      return await database.transaction((tx) async {
        // Same-Tx live credential recheck closes auth-to-read revocation gap.
        // Match AccountsDomain semantics: refresh row required, not its expiry.
        final credential = await tx.query(
          '''
SELECT a.kind FROM device d JOIN account a ON a.id=d.account_id
JOIN refresh_token r ON r.device_id=d.id
WHERE d.access_hash=? AND d.id=? AND d.account_id=?
AND d.access_expires>? AND a.disabled=0
''',
          [
            digest,
            current.deviceId,
            current.accountId,
            _accounts.clock.now().toUtc().millisecondsSinceEpoch,
          ],
        );
        if (credential.length != 1) {
          return _failure(FailureCode.unauthenticated);
        }
        if (credential.single['kind'] != 'human') {
          return _failure(FailureCode.notFound);
        }

        final sources = await tx.query(
          '''
SELECT message_id,conversation_id,sender_id,kind FROM messages
WHERE message_id=? AND conversation_id=? AND sender_id=? AND kind='text'
''',
          [source, conversation, current.accountId],
        );
        if (sources.length != 1) return _failure(FailureCode.notFound);
        // Reject ambiguous group/direct IDs; this route is tagged direct only.
        if ((await tx.query('SELECT 1 FROM social_conversations WHERE id=?', [
          conversation,
        ])).isNotEmpty) {
          return _failure(FailureCode.notFound);
        }
        final tag = await OwnerAiDirectConsent.tagInTx(tx, conversation);
        if (tag == null ||
            tag['owner_account_id'] != current.accountId ||
            !await OwnerAiDirectConsent.taggedReadInTx(
              tx,
              tag,
              current.accountId,
            )) {
          return _failure(FailureCode.notFound);
        }
        final profile = tag['ai_profile_id'] as String;
        final aiAccount = tag['ai_account_id'] as String;
        validateId(profile, kind: 'historical AI profile');
        validateId(aiAccount, kind: 'historical AI account');
        final attempt = await _ledger.getForOwnerInTx(
          tx,
          ownerAccountId: current.accountId,
          sourceMessageId: source,
          aiProfileId: profile,
        );
        if (attempt == null) return HostResponse.ok({'status': 'notAttempted'});
        if (attempt.claim.conversationId != conversation ||
            attempt.claim.aiAccountId != aiAccount ||
            attempt.claim.aiProfileId != profile) {
          return _failure(FailureCode.notFound);
        }
        return HostResponse.ok({
          'status': attempt.status.name,
          'sourceMessageId': source,
          if (attempt.replyId != null) 'replyMessageId': attempt.replyId,
          if (attempt.failureCode != null)
            'failureCode': ErrorCode.fromFailure(attempt.failureCode!).wire,
        });
      });
    } catch (_) {
      // No raw exceptions, corrupt enum values, provider prose or body in output.
      return _failure(FailureCode.internal);
    }
  }
}
