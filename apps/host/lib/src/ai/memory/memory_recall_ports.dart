import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'memory_recall_types.dart';

/// Tokenises text into the same lexical units the caller's index uses.
///
/// Recall must not import another host module just to reuse its tokenizer: the
/// composition root (P1-4) injects the exact tokenizer that built the index, so
/// query-time and index-time tokens cannot silently drift apart.
typedef RecallTokenizer = Set<String> Function(String text);

/// HMACs for query tokens, so recall can run its own scoped candidate query
/// without importing the blind-index module or its private key.
typedef RecallTokenHasher =
    Future<Result<List<String>>> Function(Iterable<String> tokens);

/// Result of re-checking the owner↔AI grant in the recall transaction.
enum RecallGrantCheck { allowed, stale, denied }

/// Verifies that this recall request still matches the live grant. The
/// composition root wires the real resolver; the default denies everything.
typedef RecallGrantVerifier =
    Future<RecallGrantCheck> Function(Tx tx, RecallRequest request);

/// Purpose authorisation port. Each purpose needs its own authorisation; the
/// default denies, so no caller can get private evidence without wiring one.
typedef RecallPurposeAuthorizer =
    Future<bool> Function(Tx tx, RecallRequest request);

Future<RecallGrantCheck> denyRecallGrant(Tx tx, RecallRequest request) async =>
    RecallGrantCheck.denied;

Future<bool> denyRecallPurpose(Tx tx, RecallRequest request) async => false;
