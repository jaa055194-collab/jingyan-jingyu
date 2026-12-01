/// Immutable metadata for a downloadable on-device model.
class LocalModelSpec {
  const LocalModelSpec({
    required this.id,
    required this.displayName,
    required this.url,
    required this.sizeBytes,
    required this.sha256,
    required this.license,
    required this.contextSize,
    required this.recommendedThreads,
  });

  final String id;
  final String displayName;
  final String url;
  final int sizeBytes;
  final String sha256;
  final String license;
  final int contextSize;
  final int recommendedThreads;
}

const localModelCatalog = <LocalModelSpec>[
  LocalModelSpec(
    id: 'qwen2.5-0.5b-q4km',
    displayName: 'Qwen2.5 0.5B Instruct (Q4_K_M)',
    url:
        'https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/'
        '9217f5db79a29953eb74d5343926648285ec7e67/'
        'qwen2.5-0.5b-instruct-q4_k_m.gguf',
    sizeBytes: 491400032,
    sha256: '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
    license: 'apache-2.0',
    contextSize: 2048,
    recommendedThreads: 4,
  ),
];

class LocalModelCatalogException implements Exception {
  const LocalModelCatalogException(this.rejectedUrl);

  final String rejectedUrl;

  @override
  String toString() =>
      'LocalModelCatalogException: unpinned model URL $rejectedUrl';
}

/// Returns [spec] only when every field matches an entry in [catalog].
LocalModelSpec validateLocalModelSpec(
  LocalModelSpec spec, [
  Iterable<LocalModelSpec> catalog = localModelCatalog,
]) {
  for (final candidate in catalog) {
    if (candidate.id == spec.id &&
        candidate.displayName == spec.displayName &&
        candidate.url == spec.url &&
        candidate.sizeBytes == spec.sizeBytes &&
        candidate.sha256 == spec.sha256 &&
        candidate.license == spec.license &&
        candidate.contextSize == spec.contextSize &&
        candidate.recommendedThreads == spec.recommendedThreads) {
      return spec;
    }
  }
  throw LocalModelCatalogException(spec.url);
}
