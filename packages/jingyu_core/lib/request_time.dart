/// R3/T1 request-level time/authorization evidence and the unified context
/// assembler.
///
/// Shared by the host (all five request paths) and the client (R3/G3a local
/// material provider / final DSH request projection) so there is exactly one
/// time source and one rendering: the host files
/// `apps/host/lib/src/ai/context/request_time_snapshot.dart` and
/// `request_context_assembler.dart` re-export this library unchanged.
library;

export 'src/time/request_context_assembler.dart';
export 'src/time/request_time_snapshot.dart';
