import 'kurolace_runtime.dart';
import 'memory_recall_service.dart' show LocalEmbedder;

/// Local Kurolace 512-dim embedding as a recall port.
///
/// The model is the bundled quantized bi-encoder (`kurolace-embed-small-zh-v1.1`)
/// opened through the existing [KurolaceRuntime]. Embedding happens entirely on
/// this machine: the port has no URL, provider or network parameter, so a cloud
/// target can never be reached from the recall path (P0-C's remote gate stays
/// untouched and the semantic channels simply stay off when this port returns
/// null).
///
/// Returning `null` is the honest degradation path: unloaded/missing model,
/// non-finite scores or an unexpected runtime failure all mean "semantic channel
/// unavailable", and lexical channels continue exactly as before.
LocalEmbedder localKurolaceEmbedder(KurolaceRuntime runtime) {
  return (String text) async {
    final query = text.trim();
    if (query.isEmpty) return null;
    try {
      final vector = runtime.embed(query);
      if (vector.length != KurolaceRuntime.embeddingDimension) return null;
      for (final value in vector) {
        if (!value.isFinite) return null;
      }
      return List<double>.unmodifiable(vector);
    } on KurolaceRuntimeUnavailable {
      return null;
    } on Object {
      return null;
    }
  };
}

/// Builds the embedder only when a Kurolace runtime is configured. `null`
/// runtime (no local assets) keeps the previous semantic-off behavior.
LocalEmbedder? localKurolaceEmbedderFor(KurolaceRuntime? runtime) =>
    runtime == null ? null : localKurolaceEmbedder(runtime);
