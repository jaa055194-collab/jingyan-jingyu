/// R3/G3b official session history preparation, seed mapping, generations and
/// incremental-sync contracts.
///
/// Kept as a separate library from `package:jingyu_core/agent_preset.dart` so
/// G3a preset/request projection and G3b history selection can be imported
/// independently; both are pure Dart and available to client, host and tests.
library;

export 'src/agent/official_history_seed.dart';
export 'src/agent/official_history_pager.dart';
export 'src/agent/official_session_generation.dart';
export 'src/agent/official_writeback.dart';
