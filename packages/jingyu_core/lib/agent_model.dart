/// R3/G3c unified Agent model protocol: typed request/event/result vocabulary,
/// route and authorization helpers, and the OpenAI-compatible wire codec.
///
/// Kept as a separate library (like `package:jingyu_core/agent_preset.dart`)
/// so host/client code that needs the model protocol imports
/// `package:jingyu_core/agent_model.dart` explicitly and the base domain
/// primitives stay dependency-free.
library;

export 'src/agent/agent_model.dart';
export 'src/agent/agent_model_protocol.dart';
export 'src/agent/agent_preset_binding.dart' show AgentModelScope;
