/// Live authorization + owner-file quota recheck for `create_document`.
///
/// R3/G8 retired the server-Agent policy store. Admission is now a neutral
/// authorization callback supplied by the caller/composition, plus the
/// retained owner_files byte/file quota. Both checks run at BOTH PR1 phases
/// (before generating and right before the blob/commit), so a revocation or an
/// exhausted owner-file budget stops the publish instead of leaving a
/// half-published document.
library;

import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';

import '../owner_files/agent_owner_files.dart';
import '../storage/database.dart';

/// Neutral, execution-plane-free authorization port. Returning false denies
/// with the stable `revoked` code; throwing is treated as a denial by the
/// pipeline.
typedef DocumentAuthorization =
    Future<bool> Function(DocumentAdmissionRequest request);

/// Production [DocumentAdmission] backed by a caller-supplied authorization
/// callback and the owner_files byte/file budget.
final class HostDocumentAdmission implements DocumentAdmission {
  HostDocumentAdmission({
    required Database database,
    required DocumentAuthorization authorize,
    this.quota = const AgentOwnerFilePolicy(),
  }) : _database = database,
       _authorize = authorize;

  final Database _database;
  final DocumentAuthorization _authorize;
  final AgentOwnerFilePolicy quota;

  @override
  Future<DocumentAdmissionDecision> admit(
    DocumentAdmissionRequest request,
  ) async {
    if (!await _authorize(request)) {
      return const DocumentAdmissionDecision.deny(
        DocumentPipelineErrorCode.revoked,
      );
    }
    final totals = await _database.query(
      'SELECT COUNT(*) AS files,COALESCE(SUM(size),0) AS bytes '
      'FROM owner_files WHERE owner_id = ?',
      [request.ownerId],
    );
    final files = totals.single['files']! as int;
    final used = totals.single['bytes']! as int;
    final incoming = request.actualBytes ?? request.estimatedBytes ?? 0;
    if (files >= quota.maxOwnerFiles ||
        used + incoming > quota.maxOwnerBytes) {
      return const DocumentAdmissionDecision.deny(
        DocumentPipelineErrorCode.quotaExceeded,
      );
    }
    return const DocumentAdmissionDecision.allow();
  }
}
