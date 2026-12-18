/// R3/G3a `jingyu-persona` agent preset, binding lock, final request
/// projection and verification.
///
/// Kept out of `package:jingyu_core/jingyu_core.dart` so the T1 request-time
/// library (`package:jingyu_core/request_time.dart`) and this agent-preset
/// surface stay separate; host/client code that needs these types imports
/// `package:jingyu_core/agent_preset.dart` explicitly.
library;

export 'src/agent/agent_preset_binding.dart';
export 'src/agent/jingyu_persona_preset.dart';
export 'src/agent/official_request_projector.dart';
