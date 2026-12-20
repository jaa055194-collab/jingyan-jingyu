/// Live authorization + owner-file quota recheck for `create_document`.
///
/// The host's write tool already re-reads the run policy once per call; this
/// port repeats that check at BOTH PR1 phases (before generating and right
/// before the blob/commit) so a revocation or an exhausted owner-file budget
/// stops the publish instead of leaving a half-published document.
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';

import '../agent/agent_owner_files.dart';
import '../agent/agent_policy_store.dart';
import '../storage/database.dart';

/// Production [DocumentAdmission] backed by the live agent policy store and
/// the owner_files byte/file budget.
final class HostDocumentAdmission implements DocumentAdmission {
  HostDocumentAdmission({
    required Database database,
    required AgentPolicyStore policies,
    this.quota = const AgentOwnerFilePolicy(),
  }) : _database = database,
       _policies = policies;

  final Database _database;
  final AgentPolicyStore _policies;
  final AgentOwnerFilePolicy quota;

  @override
  Future<DocumentAdmissionDecision> admit(
    DocumentAdmissionRequest request,
  ) async {
    final policy = await _policies.read(
      ownerId: request.ownerId,
      ai: AiId.parse(request.aiProfileId),
    );
    if (policy.isErr) {
      return const DocumentAdmissionDecision.deny(
        DocumentPipelineErrorCode.revoked,
      );
    }
    final live = policy.value;
    if (!live.enabled ||
        live.scenarios[AgentScenario.privateChat] != true ||
        !live.capabilityEnabled(AgentCapability.appWriteDocuments) ||
        live.grantFor(createDocumentTool) == AgentToolGrant.deny) {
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
